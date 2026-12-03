# frozen_string_literal: true

require_relative "wsm_client/version"
require_relative "wsm_client/errors"
require_relative "wsm_client/configuration"
require_relative "wsm_client/crypto/canonical_json"
require_relative "wsm_client/crypto/replay_cache"
require_relative "wsm_client/crypto/request_verifier"
require_relative "wsm_client/crypto/command_verifier"
require_relative "wsm_client/collectors/system"
require_relative "wsm_client/collectors/runtime"
require_relative "wsm_client/collectors/database"
require_relative "wsm_client/collectors/job_handler"
require_relative "wsm_client/collectors/delayed_job"
require_relative "wsm_client/collectors/dependencies"
require_relative "wsm_client/collectors/custom"
require_relative "wsm_client/request_stats/store"
require_relative "wsm_client/request_stats/subscriber"
require_relative "wsm_client/collectors/requests"
require_relative "wsm_client/collectors/snapshot"
require_relative "wsm_client/collectors/database_health"
require_relative "wsm_client/commands/result"
require_relative "wsm_client/commands/delayed_job"
require_relative "wsm_client/commands/dispatcher"

# The engine only loads inside a Rails app. Requiring the gem without Rails
# (e.g. from a wire-compatibility spec) still exposes the crypto classes.
require_relative "wsm_client/engine" if defined?(::Rails::Engine)

# Mountable Rails engine that a monitoring portal polls:
#
#   GET  <mount_path>/snapshot   metrics, health checks and (on request) the Gemfile.lock inventory
#   POST <mount_path>/commands   Ed25519-signed, allowlisted operational commands
#   GET  <mount_path>/database_health   table sizes, pending migrations, expensive queries, last backup
#
# The mount path comes from the host app's configuration. Every request is HMAC-authenticated,
# and anything unauthenticated gets a plain 404. Nothing runs in the background.
module WsmClient
  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
      reset_services!
    end

    # Where the host app mounts the engine (see the install generator), or nil when not configured.
    def mount_path
      configuration.normalized_mount_path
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

    # Request timings and exceptions shared by every process of the host app (see RequestStats::Store).
    def request_stats
      @request_stats ||= RequestStats::Store.new(path: configuration.request_stats_path)
    end

    def snapshot_collector
      @snapshot_collector ||= Collectors::Snapshot.new(config: configuration)
    end

    def database_health_collector
      @database_health_collector ||= Collectors::DatabaseHealth.new(
        app_root: configuration.app_root,
        backup_path: configuration.database_backup_path,
        backup_check: configuration.database_backup_check
      )
    end

    def command_dispatcher
      @command_dispatcher ||= Commands::Dispatcher.new(
        config: configuration,
        snapshot_collector: snapshot_collector,
        replay_cache: replay_cache
      )
    end

    def reset_configuration!
      @configuration = Configuration.new
      @request_stats = nil
      reset_services!
    end

    private

    def reset_services!
      @replay_cache = @request_verifier = @snapshot_collector = @command_dispatcher = nil
      @database_health_collector = nil
    end
  end
end
