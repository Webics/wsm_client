# frozen_string_literal: true

module WsmClient
  # Settings resolve in this order (first one set wins):
  #   1. config/initializers/wsm_client.rb
  #   2. WSM_* environment variables
  #   3. Rails credentials under `wsm:`
  #   4. the defaults below
  class Configuration
    DEFAULT_ALLOWED_COMMANDS = %w[health:check delayed_job:status delayed_job:restart].freeze

    # Settings that can come from ENV or credentials. ENV names are WSM_<NAME>.
    CREDENTIAL_KEYS = %i[mount_path server_id api_secret previous_api_secret public_keys allowed_portal_ips allow_remote_commands
                         database_backup_path].freeze

    # Path the host app mounts the engine at. There is no default: pick something unguessable.
    attr_accessor :mount_path

    # Credentials / connection
    attr_accessor :server_id, :api_secret, :previous_api_secret, :public_keys, :allowed_portal_ips

    # Commands
    attr_writer :allow_remote_commands
    attr_accessor :allowed_commands, :command_timeout, :max_clock_skew

    # bin/delayed_job control. Set `delayed_job_handler` to a callable `(subcommand, params) -> Hash | bool`
    # to manage workers some other way (systemd, a supervisor, ...).
    attr_accessor :delayed_job_bin, :delayed_job_workers, :delayed_job_queues, :delayed_job_pid_dir, :delayed_job_handler

    # Backup signal for GET /database_health (optional). `database_backup_path` is a glob of backup
    # files (newest mtime = last backup); `database_backup_check` is a callable returning the time of
    # the last backup (or a Hash with :last_backup_at, :size_bytes, :message) for backups stored elsewhere.
    attr_accessor :database_backup_path, :database_backup_check

    # Request timings and exceptions (see RequestStats). Requests slower than `slow_request_ms` count as slow.
    attr_writer :track_requests
    attr_accessor :slow_request_ms
    attr_accessor :request_stats_path

    # Set by the engine from the host app
    attr_accessor :app_root, :rails_env, :replay_cache_path

    attr_reader :custom_checks

    def initialize(env: ENV)
      @mount_path = env["WSM_MOUNT_PATH"]
      @server_id = env["WSM_SERVER_ID"]
      @api_secret = env["WSM_API_SECRET"]
      @previous_api_secret = env["WSM_PREVIOUS_API_SECRET"]
      @public_keys = env["WSM_PUBLIC_KEYS"] || env["WSM_PUBLIC_KEY"]
      @allowed_portal_ips = env["WSM_ALLOWED_PORTAL_IPS"]
      @allow_remote_commands = env.key?("WSM_ALLOW_REMOTE_COMMANDS") ? env["WSM_ALLOW_REMOTE_COMMANDS"] == "true" : nil

      @allowed_commands = DEFAULT_ALLOWED_COMMANDS.dup
      @command_timeout = 60
      @max_clock_skew = 60

      @delayed_job_bin = "bin/delayed_job"
      @delayed_job_workers = env["WSM_DJ_WORKERS"]&.to_i
      @delayed_job_queues = []
      @delayed_job_pid_dir = nil
      @delayed_job_handler = nil

      @database_backup_path = env["WSM_DATABASE_BACKUP_PATH"]
      @database_backup_check = nil

      @track_requests = env["WSM_TRACK_REQUESTS"] != "false"
      @slow_request_ms = (env["WSM_SLOW_REQUEST_MS"] || 1000).to_i
      @request_stats_path = nil

      @app_root = Dir.pwd
      @rails_env = env["RAILS_ENV"] || env["RACK_ENV"] || "production"
      @replay_cache_path = nil
      @custom_checks = {}
    end

    # Called by the engine before config/initializers run.
    def apply_rails_defaults(app)
      @app_root = app.root.to_s
      @rails_env = ::Rails.env.to_s
      @replay_cache_path ||= app.root.join("tmp", "wsm_client_replay_cache.json").to_s
      @request_stats_path ||= app.root.join("tmp", "wsm_client_request_stats.json").to_s
      fill_blanks_from(rails_credentials(app))
    end

    # Fills settings that are still unset; never overrides a value already set.
    def fill_blanks_from(values)
      values.each do |key, value|
        key = key.to_sym
        key = :public_keys if key == :public_key
        next unless CREDENTIAL_KEYS.include?(key)

        current = instance_variable_get("@#{key}")
        instance_variable_set("@#{key}", value) if current.nil? || current == ""
      end
    end

    def register_check(name, &block)
      raise ArgumentError, "A block is required for custom health check #{name}" unless block

      @custom_checks[name.to_s] = block
    end

    def allow_remote_commands
      @allow_remote_commands == true
    end
    alias allow_remote_commands? allow_remote_commands

    def track_requests
      @track_requests != false
    end
    alias track_requests? track_requests

    # => { "key_id" => "base64 public key" }
    # Accepts a Hash, an Array, or a String like "KEY" / "v1:KEY,v2:KEY".
    def normalized_public_keys
      return @public_keys.to_h { |k, v| [k.to_s, v.to_s.strip] }.reject { |_, v| v.empty? } if @public_keys.is_a?(Hash)

      list(@public_keys).each_with_index.to_h do |entry, idx|
        key_id, key = entry.include?(":") ? entry.split(":", 2).map(&:strip) : ["key_#{idx}", entry]
        [key_id, key]
      end
    end

    # "/abc" for "abc", "/abc/" or "/abc"; nil when unset.
    def normalized_mount_path
      path = @mount_path.to_s.strip.delete_prefix("/").delete_suffix("/")
      path.empty? ? nil : "/#{path}"
    end

    def normalized_allowed_commands
      list(@allowed_commands).uniq
    end

    def normalized_allowed_portal_ips
      list(@allowed_portal_ips)
    end

    def capabilities_payload
      {
        allow_remote_commands: allow_remote_commands?,
        allowed_commands: allow_remote_commands? ? normalized_allowed_commands : []
      }
    end

    private

    def list(value)
      items = value.is_a?(String) ? value.split(",") : Array(value)
      items.map { |v| v.to_s.strip }.reject(&:empty?)
    end

    def rails_credentials(app)
      creds = app.credentials[:wsm]
      creds.respond_to?(:to_h) ? creds.to_h : {}
    rescue StandardError
      {}
    end
  end
end
