# frozen_string_literal: true

require "open3"
require "timeout"

module WsmClient
  module Commands
    module Adapters
      # Executes `bin/delayed_job` safely via Open3 array arguments (never shell interpolation)
      # with a strict timeout and process-group cleanup.
      class BinDelayedJob
        ALLOWED_SUBCOMMANDS = %w[restart status start stop].freeze
        SAFE_QUEUE_REGEX = /\A[a-zA-Z0-9_.-]+\z/

        def initialize(config:)
          @config = config
        end

        def execute(subcommand, params: {})
          sub = subcommand.to_s
          unless ALLOWED_SUBCOMMANDS.include?(sub)
            raise CommandRejectedError.new("Unsupported bin/delayed_job subcommand '#{sub}'", reason: :not_allowed)
          end

          bin_path = resolve_bin_path
          unless File.exist?(bin_path)
            return { exit_code: 127, output: "Executable not found: #{bin_path}", timed_out: false }
          end

          argv = build_argv(bin_path, sub, params)
          env = { "RAILS_ENV" => @config.rails_env.to_s }
          run_with_timeout(env, argv, chdir: @config.app_root, timeout: @config.command_timeout)
        end

        private

        def resolve_bin_path
          configured = @config.delayed_job_bin.to_s
          if configured.start_with?("/")
            configured
          else
            File.expand_path(configured, @config.app_root)
          end
        end

        def build_argv(bin_path, subcommand, params)
          argv = [bin_path]

          workers = params["workers"] || @config.delayed_job_workers
          if %w[start restart].include?(subcommand) && workers && workers.to_i > 0
            argv << "-n"
            argv << workers.to_i.to_s
          end

          queues = Array(params["queues"] || @config.delayed_job_queues).map(&:to_s).reject(&:empty?)
          if %w[start restart].include?(subcommand) && !queues.empty?
            invalid = queues.reject { |q| SAFE_QUEUE_REGEX.match?(q) }
            unless invalid.empty?
              raise CommandRejectedError.new("Invalid queue name(s): #{invalid.join(', ')}", reason: :invalid_params)
            end

            argv << "--queues=#{queues.join(',')}"
          end

          if @config.delayed_job_pid_dir && !@config.delayed_job_pid_dir.to_s.empty?
            argv << "--pid-dir=#{@config.delayed_job_pid_dir}"
          end

          argv << subcommand
          argv
        end

        def run_with_timeout(env, argv, chdir:, timeout:)
          output = +""
          exit_code = nil
          timed_out = false
          pid = nil

          Open3.popen2e(env, *argv, chdir: chdir, pgroup: true) do |stdin, stdout_err, wait_thr|
            stdin.close
            pid = wait_thr.pid

            reader = Thread.new do
              stdout_err.each_line do |line|
                output << line if output.bytesize < Result::MAX_OUTPUT_BYTES + 256
              end
            rescue IOError
              nil
            end

            if wait_thr.join(timeout)
              exit_code = wait_thr.value.exitstatus
              reader.join(2)
            else
              timed_out = true
              terminate_process_group(pid)
              reader.join(1)
              exit_code = 124
              output << "\nCommand timed out after #{timeout}s"
            end
          end

          { exit_code: exit_code, output: output.strip, timed_out: timed_out }
        end

        def terminate_process_group(pid)
          return unless pid

          Process.kill("-TERM", pid)
          sleep 0.5
          Process.kill("-KILL", pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end
    end
  end
end
