# frozen_string_literal: true

require "json"

module WsmClient
  module Commands
    # Verifies a signed command and runs the allowlisted action. Always returns a Result.
    class Dispatcher
      def initialize(config:, snapshot_collector:, replay_cache: Crypto::ReplayCache.new)
        @snapshot_collector = snapshot_collector
        @delayed_job = DelayedJob.new(config: config)
        @verifier = Crypto::CommandVerifier.new(
          server_id: config.server_id,
          public_keys: config.normalized_public_keys,
          allowed_commands: config.normalized_allowed_commands,
          allow_remote_commands: config.allow_remote_commands?,
          max_clock_skew: config.max_clock_skew,
          replay_cache: replay_cache
        )
      end

      def dispatch(raw_command, now: Time.now.utc)
        started_at = Time.now.utc
        command_id = raw_command["command_id"] if raw_command.is_a?(Hash)

        command = @verifier.verify!(raw_command, now: now)
        params = command["params"].is_a?(Hash) ? command["params"] : {}
        outcome = execute(command["action"], params)

        status = if outcome[:timed_out] then "timed_out"
                 elsif outcome[:exit_code].to_i.zero? then "succeeded"
                 else "failed"
                 end
        build_result(command_id, status, outcome[:exit_code], outcome[:output], started_at)
      rescue CommandRejectedError => e
        build_result(command_id, "rejected", nil, "[#{e.reason}] #{e.message}", started_at)
      rescue StandardError => e
        build_result(command_id, "failed", 1, "#{e.class}: #{e.message}", started_at)
      end

      private

      def execute(action, params)
        case action
        when /\Adelayed_job:/ then @delayed_job.call(action, params)
        when "health:check" then health_check
        else raise CommandRejectedError.new("No handler registered for action '#{action}'", reason: :not_allowed)
        end
      end

      def health_check
        snapshot = @snapshot_collector.collect
        output = JSON.generate(snapshot.slice(:database, :delayed_job, :health_checks))
        { exit_code: 0, output: output, timed_out: false }
      end

      def build_result(command_id, status, exit_code, output, started_at)
        completed_at = Time.now.utc
        Result.new(
          command_id: command_id,
          status: status,
          exit_code: exit_code,
          output: output,
          started_at: started_at,
          completed_at: completed_at,
          duration_ms: ((completed_at - started_at) * 1000).round
        )
      end
    end
  end
end
