# frozen_string_literal: true

module WsmClient
  module Commands
    # Verifies incoming signed commands and routes allowlisted actions to their typed handlers.
    class Dispatcher
      def initialize(config:, verifier:, snapshot_collector:)
        @config = config
        @verifier = verifier
        @delayed_job_handler = DelayedJobHandler.new(config: config)
        @health_check_handler = HealthCheckHandler.new(snapshot_collector: snapshot_collector)
      end

      def dispatch(raw_command, now: Time.now.utc)
        started_at = Time.now.utc
        command_id = raw_command.is_a?(Hash) ? (raw_command["command_id"] || raw_command[:command_id]) : nil

        verified = @verifier.verify!(raw_command, now: now)
        action = verified["action"]
        params = verified["params"].is_a?(Hash) ? verified["params"] : {}

        exec_result = execute_action(action, params)
        completed_at = Time.now.utc
        duration_ms = ((completed_at - started_at) * 1000.0).round

        status =
          if exec_result[:timed_out]
            "timed_out"
          elsif exec_result[:exit_code].to_i.zero?
            "succeeded"
          else
            "failed"
          end

        Result.new(
          command_id: verified["command_id"],
          status: status,
          exit_code: exec_result[:exit_code],
          output: exec_result[:output],
          started_at: started_at,
          completed_at: completed_at,
          duration_ms: duration_ms
        )
      rescue CommandRejectedError => e
        completed_at = Time.now.utc
        Result.new(
          command_id: command_id,
          status: "rejected",
          exit_code: nil,
          output: "[#{e.reason}] #{e.message}",
          started_at: started_at,
          completed_at: completed_at,
          duration_ms: ((completed_at - started_at) * 1000.0).round
        )
      rescue StandardError => e
        completed_at = Time.now.utc
        Result.new(
          command_id: command_id,
          status: "failed",
          exit_code: 1,
          output: "#{e.class}: #{e.message}",
          started_at: started_at,
          completed_at: completed_at,
          duration_ms: ((completed_at - started_at) * 1000.0).round
        )
      end

      private

      def execute_action(action, params)
        case action
        when /\Adelayed_job:/
          @delayed_job_handler.call(action, params: params)
        when "health:check"
          @health_check_handler.call(action, params: params)
        else
          raise CommandRejectedError.new("No handler registered for action '#{action}'", reason: :not_allowed)
        end
      end
    end
  end
end
