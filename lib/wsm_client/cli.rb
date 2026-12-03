# frozen_string_literal: true

require "optparse"
require "time"

module WsmClient
  class CLI
    def initialize(argv)
      @argv = argv.dup
    end

    def run
      command = @argv.shift || "help"
      case command
      when "start"
        run_start
      when "once"
        run_once
      when "notify-deploy"
        run_notify_deploy
      when "version", "-v", "--version"
        puts "wsm_client #{WsmClient::VERSION}"
        0
      when "help", "-h", "--help"
        print_help
        0
      else
        warn "Unknown command: #{command}"
        print_help
        1
      end
    rescue WsmClient::Error => e
      warn "wsm_client error: #{e.message}"
      1
    end

    private

    def run_start
      options = parse_common_options
      boot_rails_if_available!(options)
      apply_cli_overrides(options)
      Daemon.new(config: WsmClient.configuration).run
      0
    end

    def run_once
      options = parse_common_options
      boot_rails_if_available!(options)
      apply_cli_overrides(options)
      WsmClient.configuration.validate!
      Daemon.new(config: WsmClient.configuration).run_once
      0
    end

    def run_notify_deploy
      options = { no_rails: false }
      deploy = { deployed_at: Time.now.utc.iso8601 }

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: wsm-client notify-deploy [options]"
        opts.on("--endpoint URL", "WSM server URL (overrides WSM_ENDPOINT)") { |v| options[:endpoint] = v }
        opts.on("--revision SHA", "Git commit SHA / release revision") { |v| deploy[:revision] = v }
        opts.on("--branch NAME", "Git branch name") { |v| deploy[:branch] = v }
        opts.on("--deployer NAME", "Person or CI system performing deploy") { |v| deploy[:deployer] = v }
        opts.on("--message TEXT", "Deploy message / release notes") { |v| deploy[:message] = v }
        opts.on("--app-root PATH", "Rails application root") { |v| options[:app_root] = v }
        opts.on("--no-rails", "Do not boot Rails environment") { options[:no_rails] = true }
      end
      parser.parse!(@argv)

      boot_rails_if_available!(options)
      apply_cli_overrides(options)
      WsmClient.configuration.validate!

      deploy[:revision] ||= Collectors::Runtime.new(
        app_root: WsmClient.configuration.app_root,
        rails_env: WsmClient.configuration.rails_env
      ).collect[:revision]

      Client.new(config: WsmClient.configuration).post_deploy(deploy.compact)
      puts "Deploy notification sent (revision=#{deploy[:revision] || 'unknown'})."
      0
    end

    def parse_common_options
      options = { no_rails: false }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: wsm-client [start|once] [options]"
        opts.on("--endpoint URL", "WSM server URL (overrides WSM_ENDPOINT)") { |v| options[:endpoint] = v }
        opts.on("--app-root PATH", "Rails application root") { |v| options[:app_root] = v }
        opts.on("--interval SECONDS", Integer, "Heartbeat interval in seconds") { |v| options[:interval] = v }
        opts.on("--pid-file PATH", "PID file path") { |v| options[:pid_file] = v }
        opts.on("--no-rails", "Run without booting Rails config/environment.rb") { options[:no_rails] = true }
      end
      parser.parse!(@argv)
      options
    end

    def boot_rails_if_available!(options)
      return if options[:no_rails]

      root = options[:app_root] || Dir.pwd
      env_file = File.join(root, "config", "environment.rb")
      return unless File.file?(env_file)

      require File.expand_path(env_file)
    end

    def apply_cli_overrides(options)
      cfg = WsmClient.configuration
      cfg.endpoint = options[:endpoint] if options[:endpoint]
      cfg.app_root = File.expand_path(options[:app_root]) if options[:app_root]
      cfg.heartbeat_interval = options[:interval] if options[:interval]
      cfg.pid_file = options[:pid_file] if options[:pid_file]
    end

    def print_help
      puts <<~HELP
        wsm-client v#{WsmClient::VERSION} — WSM Client CLI

        Commands:
          notify-deploy  Notify WSM of a deployment (Capistrano / CI hook)
          start          Start the optional standalone outbound monitoring daemon
          once           Send a single outbound heartbeat and process pending commands
          version        Print version
          help           Show this help message
      HELP
    end
  end
end
