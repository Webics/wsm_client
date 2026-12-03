# frozen_string_literal: true

module WsmClient
  module Commands
    class DelayedJobHandler
      def initialize(config:)
        @config = config
        @adapter = build_adapter(config)
      end

      def call(action, params: {})
        case action
        when "delayed_job:restart"
          @adapter.execute("restart", params: params)
        when "delayed_job:status"
          @adapter.execute("status", params: params)
        when "delayed_job:start"
          @adapter.execute("start", params: params)
        when "delayed_job:stop"
          @adapter.execute("stop", params: params)
        when "delayed_job:retry_failed"
          retry_failed_jobs(params)
        when "delayed_job:clear_failed"
          clear_failed_jobs(params)
        else
          raise CommandRejectedError.new("Unknown delayed_job action '#{action}'", reason: :not_allowed)
        end
      end

      private

      def build_adapter(config)
        case config.delayed_job_adapter.to_sym
        when :bin_delayed_job
          Adapters::BinDelayedJob.new(config: config)
        when :custom
          Adapters::Custom.new(handler: config.delayed_job_custom_handler)
        else
          raise ConfigurationError, "Unknown delayed_job_adapter: #{config.delayed_job_adapter}"
        end
      end

      def retry_failed_jobs(params)
        return { exit_code: 1, output: "ActiveRecord is not loaded", timed_out: false } unless defined?(::ActiveRecord::Base)

        queue = params["queue"]
        updated = ::ActiveRecord::Base.connection_pool.with_connection do |conn|
          if queue && !queue.to_s.empty?
            sql = ::ActiveRecord::Base.sanitize_sql_array([
              "UPDATE delayed_jobs SET failed_at = NULL, locked_at = NULL, locked_by = NULL, attempts = 0, run_at = CURRENT_TIMESTAMP WHERE failed_at IS NOT NULL AND queue = ?",
              queue.to_s
            ])
            conn.update(sql)
          else
            conn.update("UPDATE delayed_jobs SET failed_at = NULL, locked_at = NULL, locked_by = NULL, attempts = 0, run_at = CURRENT_TIMESTAMP WHERE failed_at IS NOT NULL")
          end
        end

        { exit_code: 0, output: "Re-queued #{updated} failed delayed job(s).", timed_out: false }
      end

      def clear_failed_jobs(params)
        return { exit_code: 1, output: "ActiveRecord is not loaded", timed_out: false } unless defined?(::ActiveRecord::Base)

        queue = params["queue"]
        deleted = ::ActiveRecord::Base.connection_pool.with_connection do |conn|
          if queue && !queue.to_s.empty?
            sql = ::ActiveRecord::Base.sanitize_sql_array([
              "DELETE FROM delayed_jobs WHERE failed_at IS NOT NULL AND queue = ?",
              queue.to_s
            ])
            conn.delete(sql)
          else
            conn.delete("DELETE FROM delayed_jobs WHERE failed_at IS NOT NULL")
          end
        end

        { exit_code: 0, output: "Cleared #{deleted} failed delayed job(s).", timed_out: false }
      end
    end
  end
end
