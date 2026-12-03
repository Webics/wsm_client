# frozen_string_literal: true

require_relative "wsm_client/version"
require_relative "wsm_client/errors"
require_relative "wsm_client/configuration"
require_relative "wsm_client/crypto/canonical_json"
require_relative "wsm_client/crypto/hmac_signer"
require_relative "wsm_client/crypto/replay_cache"
require_relative "wsm_client/crypto/request_verifier"
require_relative "wsm_client/crypto/command_verifier"
require_relative "wsm_client/collectors/system"
require_relative "wsm_client/collectors/runtime"
require_relative "wsm_client/collectors/database"
require_relative "wsm_client/collectors/delayed_job"
require_relative "wsm_client/collectors/dependencies"
require_relative "wsm_client/collectors/custom"
require_relative "wsm_client/collectors/snapshot"
require_relative "wsm_client/commands/result"
require_relative "wsm_client/commands/adapters/bin_delayed_job"
require_relative "wsm_client/commands/adapters/custom"
require_relative "wsm_client/commands/delayed_job_handler"
require_relative "wsm_client/commands/health_check_handler"
require_relative "wsm_client/commands/dispatcher"
require_relative "wsm_client/client"
require_relative "wsm_client/daemon"
require_relative "wsm_client/cli"
require_relative "wsm_client/rack_app"

if defined?(::Rails::Engine)
  require_relative "wsm_client/engine"
elsif defined?(::Rails::Railtie)
  require_relative "wsm_client/railtie"
end

module WsmClient
  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
      reset_runtime_services!
      configuration
    end

    def register_check(name, &block)
      configuration.register_check(name, &block)
    end

    def replay_cache
      @replay_cache ||= Crypto::ReplayCache.new(path: configuration.replay_cache_path)
    end

    def request_verifier
      @request_verifier ||= Crypto::RequestVerifier.new(config: configuration, replay_cache: replay_cache)
    end

    def snapshot_collector
      @snapshot_collector ||= Collectors::Snapshot.new(config: configuration)
    end

    def command_dispatcher
      @command_dispatcher ||= begin
        verifier = Crypto::CommandVerifier.new(
          server_id: configuration.server_id,
          public_keys: configuration.normalized_public_keys,
          allowed_commands: configuration.normalized_allowed_commands,
          allow_remote_commands: configuration.allow_remote_commands,
          max_clock_skew: configuration.max_clock_skew,
          replay_cache: replay_cache
        )
        Commands::Dispatcher.new(
          config: configuration,
          verifier: verifier,
          snapshot_collector: snapshot_collector
        )
      end
    end

    def reset_runtime_services!
      @replay_cache = nil
      @request_verifier = nil
      @snapshot_collector = nil
      @command_dispatcher = nil
    end

    def reset_configuration!
      @configuration = Configuration.new
      reset_runtime_services!
    end
  end
end
