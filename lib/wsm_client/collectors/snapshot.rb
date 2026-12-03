# frozen_string_literal: true

require "time"

module WsmClient
  module Collectors
    class Snapshot
      def initialize(config:)
        @config = config
        @system = System.new(app_root: config.app_root)
        @runtime = Runtime.new(app_root: config.app_root, rails_env: config.rails_env)
        @database = Database.new
        @delayed_job = DelayedJob.new(app_root: config.app_root, pid_dir: config.delayed_job_pid_dir)
        @dependencies = Dependencies.new(app_root: config.app_root)
        @custom = Custom.new(checks: config.custom_checks)
        @mutex = Mutex.new
        @last_sent_lockfile_sha = nil
      end

      # include_dependencies:
      #   :auto  -> include only when Gemfile.lock SHA changed since last mark_dependencies_sent! (daemon mode)
      #   true   -> always parse and include full dependency list
      #   false  -> only include dependencies_sha256 fingerprint without parsing Gemfile.lock (engine mode)
      def collect(include_dependencies: :auto, force_dependencies: false)
        current_sha = @dependencies.fingerprint
        should_include_deps =
          if force_dependencies || include_dependencies == true
            true
          elsif include_dependencies == false
            false
          else
            last_sha = @mutex.synchronize { @last_sent_lockfile_sha }
            !current_sha.nil? && current_sha != last_sha
          end

        payload = {
          agent_version: WsmClient::VERSION,
          recorded_at: Time.now.utc.iso8601,
          capabilities: @config.capabilities_payload,
          system: @system.collect,
          runtime: @runtime.collect,
          database: @database.collect,
          delayed_job: @delayed_job.collect,
          health_checks: @custom.collect,
          dependencies_sha256: current_sha
        }

        if should_include_deps
          payload[:dependencies] = @dependencies.collect
        end

        payload
      end

      def mark_dependencies_sent!(sha)
        return unless sha

        @mutex.synchronize { @last_sent_lockfile_sha = sha }
      end
    end
  end
end
