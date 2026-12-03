# frozen_string_literal: true

require "open3"

module WsmClient
  module Commands
    # delayed_job:* actions. Worker processes are managed through `bin/delayed_job`
    # (Open3 array arguments, never a shell) or through `config.delayed_job_handler`.
    # Failed-job maintenance runs straight against the delayed_jobs table.
    class DelayedJob
      PROCESS_ACTIONS = %w[start stop restart status].freeze
      SAFE_QUEUE = /\A[a-zA-Z0-9_.-]+\z/
      RETRY_FAILED_SQL = "UPDATE delayed_jobs SET failed_at = NULL, locked_at = NULL, locked_by = NULL, " \
                         "attempts = 0, run_at = CURRENT_TIMESTAMP WHERE failed_at IS NOT NULL"
      CLEAR_FAILED_SQL = "DELETE FROM delayed_jobs WHERE failed_at IS NOT NULL"
      # Single-job actions only touch a job that has failed for good, never one that is
      # waiting or being worked on. Job ids are integers (default) or UUIDs.
      SAFE_JOB_ID = /\A(?:[1-9][0-9]{0,18}|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\z/
      RETRY_JOB_SQL = "UPDATE delayed_jobs SET failed_at = NULL, locked_at = NULL, locked_by = NULL, " \
                      "attempts = 0, run_at = CURRENT_TIMESTAMP WHERE id = ? AND failed_at IS NOT NULL"
      DELETE_JOB_SQL = "DELETE FROM delayed_jobs WHERE id = ? AND failed_at IS NOT NULL"

      def initialize(config:)
        @config = config
      end

      # Returns { exit_code:, output:, timed_out: }
      def call(action, params)
        subcommand = action.delete_prefix("delayed_job:")

        case subcommand
        when *PROCESS_ACTIONS then manage_workers(subcommand, params)
        when "retry_failed", "clear_failed" then maintain_failed(subcommand, params["queue"])
        when "retry_job", "delete_job" then maintain_job(subcommand, params["job_id"])
        else raise CommandRejectedError.new("Unknown delayed_job action '#{action}'", reason: :not_allowed)
        end
      end

      private

      def manage_workers(subcommand, params)
        return normalize(@config.delayed_job_handler.call(subcommand, params), subcommand) if @config.delayed_job_handler

        bin = File.expand_path(@config.delayed_job_bin.to_s, @config.app_root)
        return { exit_code: 127, output: "Executable not found: #{bin}", timed_out: false } unless File.exist?(bin)

        run([bin, *options_for(subcommand, params), subcommand])
      end

      def options_for(subcommand, params)
        opts = []

        if %w[start restart].include?(subcommand)
          workers = (params["workers"] || @config.delayed_job_workers).to_i
          opts.push("-n", workers.to_s) if workers.positive?

          queues = Array(params["queues"] || @config.delayed_job_queues).map(&:to_s).reject(&:empty?)
          invalid = queues.grep_v(SAFE_QUEUE)
          raise CommandRejectedError.new("Invalid queue name(s): #{invalid.join(', ')}", reason: :invalid_params) if invalid.any?

          opts << "--queues=#{queues.join(',')}" if queues.any?
        end

        opts << "--pid-dir=#{@config.delayed_job_pid_dir}" unless @config.delayed_job_pid_dir.to_s.empty?
        opts
      end

      def run(argv)
        timeout = @config.command_timeout
        env = { "RAILS_ENV" => @config.rails_env.to_s }

        Open3.popen2e(env, *argv, chdir: @config.app_root, pgroup: true) do |stdin, out, wait|
          stdin.close
          output = +""
          reader = Thread.new do
            out.each_line { |line| output << line if output.bytesize <= Result::MAX_OUTPUT_BYTES }
          rescue IOError
            nil
          end

          if wait.join(timeout)
            reader.join(2)
            { exit_code: wait.value.exitstatus, output: output.strip, timed_out: false }
          else
            kill_group(wait.pid)
            reader.join(1)
            { exit_code: 124, output: "#{output.strip}\nCommand timed out after #{timeout}s".strip, timed_out: true }
          end
        end
      end

      def kill_group(pid)
        Process.kill("-TERM", pid)
        sleep 0.5
        Process.kill("-KILL", pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def normalize(result, subcommand)
        case result
        when Hash
          r = result.transform_keys(&:to_sym)
          { exit_code: r.fetch(:exit_code, 0), output: r[:output].to_s, timed_out: r[:timed_out] == true }
        when false
          { exit_code: 1, output: "delayed_job_handler returned false for #{subcommand}", timed_out: false }
        else
          { exit_code: 0, output: (result == true ? "delayed_job_handler succeeded for #{subcommand}" : result.to_s), timed_out: false }
        end
      end

      def maintain_failed(subcommand, queue)
        return { exit_code: 1, output: "ActiveRecord is not loaded", timed_out: false } unless defined?(::ActiveRecord::Base)

        sql = subcommand == "retry_failed" ? RETRY_FAILED_SQL : CLEAR_FAILED_SQL
        sql = ::ActiveRecord::Base.sanitize_sql_array(["#{sql} AND queue = ?", queue.to_s]) unless queue.to_s.empty?
        count = ::ActiveRecord::Base.connection_pool.with_connection do |conn|
          subcommand == "retry_failed" ? conn.update(sql) : conn.delete(sql)
        end

        verb = subcommand == "retry_failed" ? "Re-queued" : "Cleared"
        { exit_code: 0, output: "#{verb} #{count} failed delayed job(s).", timed_out: false }
      end

      def maintain_job(subcommand, job_id)
        job_id = job_id.to_s
        raise CommandRejectedError.new("Invalid or missing job_id", reason: :invalid_params) unless job_id.match?(SAFE_JOB_ID)
        return { exit_code: 1, output: "ActiveRecord is not loaded", timed_out: false } unless defined?(::ActiveRecord::Base)

        retry_job = subcommand == "retry_job"
        sql = ::ActiveRecord::Base.sanitize_sql_array([retry_job ? RETRY_JOB_SQL : DELETE_JOB_SQL, job_id])
        count = ::ActiveRecord::Base.connection_pool.with_connection do |conn|
          retry_job ? conn.update(sql) : conn.delete(sql)
        end

        if count.to_i.zero?
          { exit_code: 1, output: "Delayed job #{job_id} not found or not failed; nothing changed.", timed_out: false }
        else
          verb = retry_job ? "Re-queued" : "Deleted"
          { exit_code: 0, output: "#{verb} failed delayed job #{job_id}.", timed_out: false }
        end
      end
    end
  end
end
