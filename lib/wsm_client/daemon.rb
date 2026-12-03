# frozen_string_literal: true

module WsmClient
  class Daemon
    MAX_BACKOFF_SECONDS = 300

    def initialize(config: WsmClient.configuration, client: nil, snapshot_collector: nil, dispatcher: nil)
      @config = config
      @client = client || Client.new(config: config)
      @snapshot_collector = snapshot_collector || Collectors::Snapshot.new(config: config)
      @dispatcher = dispatcher || build_dispatcher
      @running = false
      @force_dependencies = false
      @consecutive_failures = 0
    end

    def run
      @config.validate!
      @running = true
      install_signal_handlers
      write_pid_file if @config.pid_file

      @config.logger.info("Starting wsm_client v#{WsmClient::VERSION} for server #{@config.server_id} (interval: #{@config.heartbeat_interval}s)")

      while @running
        cycle_sleep = run_once
        interruptible_sleep(cycle_sleep) if @running
      end
    ensure
      remove_pid_file if @config.pid_file
      @config.logger.info("wsm_client stopped.")
    end

    def stop
      @running = false
    end

    # Runs a single heartbeat + command processing cycle. Returns recommended sleep duration in seconds.
    def run_once
      snapshot = @snapshot_collector.collect(force_dependencies: @force_dependencies)
      response = @client.post_heartbeat(snapshot)

      @consecutive_failures = 0
      if snapshot[:dependencies] && snapshot[:dependencies_sha256]
        @snapshot_collector.mark_dependencies_sent!(snapshot[:dependencies_sha256])
      end
      @force_dependencies = response["request_dependencies"] == true

      commands = Array(response["commands"])
      process_commands(commands) unless commands.empty?

      next_interval = response["poll_interval"]&.to_i
      if next_interval && next_interval >= 5
        next_interval
      else
        @config.heartbeat_interval
      end
    rescue AuthenticationError => e
      @consecutive_failures += 1
      @config.logger.error("Authentication failure: #{e.message}")
      backoff_seconds
    rescue StandardError => e
      @consecutive_failures += 1
      @config.logger.warn("Heartbeat failed (attempt #{@consecutive_failures}): #{e.message}")
      backoff_seconds
    end

    private

    def build_dispatcher
      replay_cache = Crypto::ReplayCache.new(path: @config.replay_cache_path)
      verifier = Crypto::CommandVerifier.new(
        server_id: @config.server_id,
        public_keys: @config.normalized_public_keys,
        allowed_commands: @config.normalized_allowed_commands,
        allow_remote_commands: @config.allow_remote_commands,
        max_clock_skew: @config.max_clock_skew,
        replay_cache: replay_cache
      )

      Commands::Dispatcher.new(
        config: @config,
        verifier: verifier,
        snapshot_collector: @snapshot_collector
      )
    end

    def process_commands(commands)
      commands.each do |raw_cmd|
        result = @dispatcher.dispatch(raw_cmd)
        @config.logger.info("Command #{result.command_id} finished with status=#{result.status} exit_code=#{result.exit_code}")

        next unless result.command_id

        @client.post_command_result(result.command_id, result.to_h)
      rescue StandardError => e
        @config.logger.error("Failed to report command result: #{e.message}")
      end
    end

    def backoff_seconds
      base = [@config.heartbeat_interval, 10].min
      [base * (2**[@consecutive_failures - 1, 5].min), MAX_BACKOFF_SECONDS].min
    end

    def install_signal_handlers
      %w[INT TERM].each do |sig|
        Signal.trap(sig) { @running = false }
      end
    rescue ArgumentError
      nil
    end

    def interruptible_sleep(seconds)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      while @running && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep([remaining, 0.5].min) if remaining > 0
      end
    end

    def write_pid_file
      File.write(@config.pid_file, "#{Process.pid}\n")
    rescue StandardError => e
      @config.logger.warn("Could not write PID file #{@config.pid_file}: #{e.message}")
    end

    def remove_pid_file
      File.delete(@config.pid_file) if File.exist?(@config.pid_file)
    rescue StandardError
      nil
    end
  end
end
