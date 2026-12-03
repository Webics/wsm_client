# frozen_string_literal: true

module WsmClient
  module RequestStats
    # Feeds WsmClient.request_stats from the host app:
    #
    # - `process_action.action_controller` notifications give every controller action's duration,
    #   status, DB and view time, and any exception the action raised;
    # - the Rails error reporter (Rails.error) catches unhandled exceptions raised elsewhere,
    #   for example in middleware or Active Job.
    #
    # Exceptions that Rails answers with a 4xx (RecordNotFound, RoutingError, InvalidAuthenticityToken, ...)
    # are not counted as errors. The engine's own requests are skipped. Every hook swallows its own
    # errors: monitoring must never break the host app.
    module Subscriber
      COUNTED_IVAR = :@__wsm_client_counted

      class << self
        def install!
          return if @installed

          @installed = true
          ::ActiveSupport::Notifications.subscribe("process_action.action_controller") do |*args|
            event = args.first.is_a?(::ActiveSupport::Notifications::Event) ? args.first : ::ActiveSupport::Notifications::Event.new(*args)
            on_process_action(event)
          end
          ::Rails.error.subscribe(ErrorReporterSubscriber.new) if defined?(::Rails) && ::Rails.respond_to?(:error)
          at_exit { flush_quietly }
        end

        def installed?
          @installed == true
        end

        def on_process_action(event)
          config = WsmClient.configuration
          return unless config.track_requests?

          payload = event.payload
          controller = payload[:controller].to_s
          return if controller.empty? || controller.start_with?("WsmClient::")

          exception = payload[:exception_object]
          status = (payload[:status] || (exception ? status_for(exception) : 200)).to_i
          name = "#{controller}##{payload[:action]}"

          WsmClient.request_stats.record_request(
            name: name, method: payload[:method].to_s, status: status, duration_ms: event.duration,
            db_ms: payload[:db_runtime], view_ms: payload[:view_runtime], slow_ms: config.slow_request_ms
          )
          record_exception(exception, endpoint: name, source: "request") if exception && status >= 500
        rescue StandardError
          nil
        end

        def on_error_report(error, handled:, context: {}, source: nil)
          return if handled || !WsmClient.configuration.track_requests?
          return if error.instance_variable_defined?(COUNTED_IVAR)
          return if status_for(error) < 500

          src = source.to_s
          kind = if src.include?("action_dispatch") || src.include?("action_controller") then "request"
                 elsif src.include?("active_job") || src.include?("job") then "job"
                 else src.empty? ? "other" : src[0, 60]
                 end
          endpoint = context.is_a?(Hash) ? endpoint_from_context(context) : nil
          record_exception(error, endpoint: endpoint, source: kind)
        rescue StandardError
          nil
        end

        # HTTP status Rails renders for an exception (500 for anything not in rescue_responses).
        def status_for(exception)
          return 500 unless defined?(::ActionDispatch::ExceptionWrapper)

          ::ActionDispatch::ExceptionWrapper.status_code_for_exception(exception.class.name).to_i
        rescue StandardError
          500
        end

        private

        def record_exception(exception, endpoint:, source:)
          WsmClient.request_stats.record_exception(
            exception, endpoint: endpoint, source: source, app_root: WsmClient.configuration.app_root
          )
          exception.instance_variable_set(COUNTED_IVAR, true) unless exception.frozen?
        end

        def endpoint_from_context(context)
          if (job = context[:job])
            job.class.name
          elsif (controller = context[:controller])
            controller.is_a?(String) ? controller : "#{controller.class.name}##{controller.action_name}"
          end
        rescue StandardError
          nil
        end

        def flush_quietly
          WsmClient.request_stats.flush!(blocking: false)
        rescue StandardError
          nil
        end
      end

      # Rails.error subscriber (Rails 7.1+ passes `source:`).
      class ErrorReporterSubscriber
        def report(error, handled:, severity: nil, context: {}, source: nil, **)
          Subscriber.on_error_report(error, handled: handled, context: context, source: source)
        end
      end
    end
  end
end
