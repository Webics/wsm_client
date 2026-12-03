# frozen_string_literal: true

require "time"

module WsmClient
  module Collectors
    # Builds the payload served at GET /snapshot. The Gemfile.lock inventory is only
    # parsed when the portal asks for it; its SHA-256 is always included so the portal
    # can tell when to ask.
    class Snapshot
      def initialize(config:)
        @config = config
        @system = System.new(app_root: config.app_root)
        @runtime = Runtime.new(app_root: config.app_root, rails_env: config.rails_env)
        @database = Database.new
        @delayed_job = DelayedJob.new(app_root: config.app_root, pid_dir: config.delayed_job_pid_dir)
        @dependencies = Dependencies.new(app_root: config.app_root)
        @custom = Custom.new(checks: config.custom_checks)
        @requests = Requests.new(config: config)
      end

      def collect(include_dependencies: false)
        payload = {
          agent_version: WsmClient::VERSION,
          recorded_at: Time.now.utc.iso8601,
          capabilities: @config.capabilities_payload,
          system: @system.collect,
          runtime: @runtime.collect,
          database: @database.collect,
          delayed_job: @delayed_job.collect,
          health_checks: @custom.collect,
          requests: @requests.collect,
          dependencies_sha256: @dependencies.fingerprint
        }
        payload[:dependencies] = @dependencies.collect if include_dependencies
        payload
      end
    end
  end
end
