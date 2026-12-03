# frozen_string_literal: true

require "logger"
require "uri"

module WsmClient
  class Configuration
    DEFAULT_HEARTBEAT_INTERVAL = 30
    DEFAULT_COMMAND_TIMEOUT = 60
    DEFAULT_ALLOWED_COMMANDS = %w[
      health:check
      delayed_job:status
      delayed_job:restart
    ].freeze

    attr_accessor :endpoint,
                  :server_id,
                  :api_secret,
                  :previous_api_secret,
                  :public_keys,
                  :allowed_portal_ips,
                  :app_root,
                  :rails_env,
                  :heartbeat_interval,
                  :http_open_timeout,
                  :http_read_timeout,
                  :allow_insecure_http,
                  :allow_remote_commands,
                  :allowed_commands,
                  :command_timeout,
                  :max_clock_skew,
                  :delayed_job_adapter,
                  :delayed_job_bin,
                  :delayed_job_workers,
                  :delayed_job_queues,
                  :delayed_job_pid_dir,
                  :delayed_job_custom_handler,
                  :replay_cache_path,
                  :pid_file,
                  :logger

    alias portal_url endpoint
    alias portal_url= endpoint=
    alias public_key public_keys
    alias public_key= public_keys=
    alias allowed_ips allowed_portal_ips
    alias allowed_ips= allowed_portal_ips=

    attr_reader :custom_checks

    def initialize
      @endpoint = ENV["WSM_ENDPOINT"] || ENV["WSM_PORTAL_URL"]
      @server_id = ENV["WSM_SERVER_ID"]
      @api_secret = ENV["WSM_API_SECRET"]
      @previous_api_secret = ENV["WSM_PREVIOUS_API_SECRET"]
      @public_keys = parse_env_public_keys(ENV["WSM_PUBLIC_KEYS"] || ENV["WSM_PUBLIC_KEY"])
      @allowed_portal_ips = parse_env_list(ENV["WSM_ALLOWED_IPS"] || ENV["WSM_ALLOWED_PORTAL_IPS"])
      @app_root = default_app_root
      @rails_env = ENV["RAILS_ENV"] || ENV["RACK_ENV"] || "production"
      @heartbeat_interval = (ENV["WSM_HEARTBEAT_INTERVAL"] || DEFAULT_HEARTBEAT_INTERVAL).to_i
      @http_open_timeout = 10
      @http_read_timeout = 15
      @allow_insecure_http = ENV["WSM_ALLOW_INSECURE_HTTP"] == "true"
      @allow_remote_commands = ENV["WSM_ALLOW_REMOTE_COMMANDS"] == "true"
      @allowed_commands = DEFAULT_ALLOWED_COMMANDS.dup
      @command_timeout = DEFAULT_COMMAND_TIMEOUT
      @max_clock_skew = 60
      @delayed_job_adapter = :bin_delayed_job
      @delayed_job_bin = "bin/delayed_job"
      @delayed_job_workers = ENV["WSM_DJ_WORKERS"]&.to_i
      @delayed_job_queues = []
      @delayed_job_pid_dir = nil
      @delayed_job_custom_handler = nil
      @replay_cache_path = nil
      @pid_file = nil
      @custom_checks = {}
      @logger = Logger.new($stdout).tap do |log|
        log.level = Logger::INFO
        log.progname = "wsm_client"
      end
    end

    # Loads defaults and encrypted `Rails.application.credentials.wsm` settings.
    # Precedence: WsmClient.configure > WSM_* ENV > Rails credentials > defaults.
    def load_from_rails!(app)
      @app_root = app.root.to_s
      @rails_env = ::Rails.env.to_s
      @replay_cache_path ||= app.root.join("tmp", "wsm_client_replay_cache.json").to_s

      creds = extract_rails_credentials(app)
      return self if creds.empty?

      @endpoint ||= creds[:endpoint] || creds[:portal_url]
      @server_id ||= creds[:server_id]
      @api_secret ||= creds[:api_secret]
      @previous_api_secret ||= creds[:previous_api_secret]

      if normalized_public_keys.empty?
        cred_keys = creds[:public_keys] || creds[:public_key]
        @public_keys = cred_keys if cred_keys
      end

      if Array(@allowed_portal_ips).empty?
        cred_ips = creds[:allowed_ips] || creds[:allowed_portal_ips]
        @allowed_portal_ips = Array(cred_ips).map(&:to_s) if cred_ips
      end

      if !ENV.key?("WSM_ALLOW_REMOTE_COMMANDS") && !creds[:allow_remote_commands].nil?
        @allow_remote_commands = creds[:allow_remote_commands] == true
      end

      if creds[:allowed_commands].is_a?(Array) && !creds[:allowed_commands].empty?
        @allowed_commands = creds[:allowed_commands].map(&:to_s)
      end

      @delayed_job_bin = creds[:delayed_job_bin].to_s if creds[:delayed_job_bin]
      @delayed_job_workers ||= creds[:delayed_job_workers]&.to_i if creds[:delayed_job_workers]
      @delayed_job_queues = Array(creds[:delayed_job_queues]).map(&:to_s) if creds[:delayed_job_queues]

      self
    end

    def register_check(name, &block)
      raise ArgumentError, "A block is required for custom health check #{name}" unless block

      @custom_checks[name.to_s] = block
    end

    def validate!(require_endpoint: true)
      validate_endpoint! if require_endpoint || !blank?(@endpoint)
      raise ConfigurationError, "server_id is required" if blank?(@server_id)
      raise ConfigurationError, "api_secret is required" if blank?(@api_secret)

      if @allow_remote_commands && normalized_public_keys.empty?
        raise ConfigurationError,
              "public_key (or public_keys) must be configured when allow_remote_commands is enabled"
      end

      if @heartbeat_interval < 5
        raise ConfigurationError, "heartbeat_interval must be at least 5 seconds"
      end

      true
    end

    def validate_engine!
      validate!(require_endpoint: false)
    end

    def normalized_public_keys
      case @public_keys
      when Hash
        @public_keys.transform_keys(&:to_s).reject { |_, v| blank?(v) }
      when Array
        @public_keys.reject { |v| blank?(v) }.each_with_index.to_h { |v, i| ["key_#{i}", v.to_s.strip] }
      when String
        blank?(@public_keys) ? {} : { "default" => @public_keys.strip }
      else
        {}
      end
    end

    def normalized_allowed_commands
      Array(@allowed_commands).map(&:to_s).uniq
    end

    def capabilities_payload
      {
        allow_remote_commands: !!@allow_remote_commands,
        allowed_commands: @allow_remote_commands ? normalized_allowed_commands : [],
        delayed_job_adapter: @delayed_job_adapter.to_s
      }
    end

    private

    def validate_endpoint!
      raise ConfigurationError, "endpoint is required (set config.endpoint or WSM_ENDPOINT)" if blank?(@endpoint)

      uri = URI.parse(@endpoint.to_s.strip)
      unless %w[http https].include?(uri.scheme) && !blank?(uri.host)
        raise ConfigurationError, "endpoint must be a valid http(s) URL"
      end

      if uri.scheme == "http" && !@allow_insecure_http
        raise ConfigurationError,
              "endpoint must use https:// (set allow_insecure_http = true only for local development)"
      end
    rescue URI::InvalidURIError => e
      raise ConfigurationError, "Invalid endpoint: #{e.message}"
    end

    def extract_rails_credentials(app)
      return {} unless app.respond_to?(:credentials)

      raw = app.credentials.dig(:wsm)
      raw.is_a?(Hash) ? raw.transform_keys(&:to_sym) : {}
    rescue StandardError
      {}
    end

    def default_app_root
      if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
        ::Rails.root.to_s
      else
        Dir.pwd
      end
    end

    def parse_env_public_keys(raw)
      return {} if blank?(raw)

      keys = {}
      raw.split(",").map(&:strip).reject(&:empty?).each_with_index do |entry, idx|
        if entry.include?(":")
          k, v = entry.split(":", 2)
          keys[k.strip] = v.strip
        else
          keys["key_#{idx}"] = entry
        end
      end
      keys
    end

    def parse_env_list(raw)
      return [] if blank?(raw)

      raw.split(",").map(&:strip).reject(&:empty?)
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end
  end
end
