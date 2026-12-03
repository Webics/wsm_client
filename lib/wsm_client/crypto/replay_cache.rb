# frozen_string_literal: true

require "json"
require "fileutils"

module WsmClient
  module Crypto
    # Bounded TTL cache preventing the same command_id or request nonce from ever
    # executing twice. When a disk `path` is provided, reads and writes use an
    # exclusive file lock (`flock`) so multi-worker Puma deployments share replay
    # state safely across processes.
    class ReplayCache
      DEFAULT_TTL = 600 # 10 minutes
      MAX_ENTRIES = 5_000

      def initialize(path: nil, ttl: DEFAULT_TTL)
        @path = path
        @ttl = ttl
        @mutex = Mutex.new
        @entries = {}
        load_from_disk if @path
      end

      def seen?(command_id, now: Time.now.to_i)
        id = command_id.to_s
        @mutex.synchronize do
          if @path
            with_locked_store(now: now, write: false) { |entries| entries.key?(id) }
          else
            prune!(@entries, now)
            @entries.key?(id)
          end
        end
      end

      # Atomically records command_id if unseen. Returns true if newly recorded, false if already seen.
      def record_if_new(command_id, now: Time.now.to_i)
        id = command_id.to_s
        @mutex.synchronize do
          if @path
            with_locked_store(now: now, write: true) do |entries|
              next false if entries.key?(id)

              entries[id] = now + @ttl
              trim_to_max!(entries)
              true
            end
          else
            prune!(@entries, now)
            return false if @entries.key?(id)

            @entries[id] = now + @ttl
            trim_to_max!(@entries)
            true
          end
        end
      end

      private

      def prune!(entries, now)
        entries.delete_if { |_, exp| exp <= now }
      end

      def trim_to_max!(entries)
        return if entries.size <= MAX_ENTRIES

        overflow = entries.size - MAX_ENTRIES
        entries.keys.first(overflow).each { |k| entries.delete(k) }
      end

      def load_from_disk
        return unless File.exist?(@path)

        data = parse_entries(File.read(@path), Time.now.to_i)
        @entries.merge!(data)
      rescue StandardError
        @entries = {}
      end

      def with_locked_store(now:, write:)
        FileUtils.mkdir_p(File.dirname(@path))
        File.open(@path, File::RDWR | File::CREAT, 0o600) do |file|
          file.flock(write ? File::LOCK_EX : File::LOCK_SH)
          disk_entries = parse_entries(file.read, now)
          @entries.merge!(disk_entries)
          prune!(@entries, now)

          result = yield(@entries)

          if write && result
            file.rewind
            file.truncate(0)
            file.write(JSON.generate(@entries))
            file.flush
          end

          result
        end
      rescue StandardError
        # Fallback to in-memory protection if disk path is unwritable
        prune!(@entries, now)
        yield(@entries)
      end

      def parse_entries(raw, now)
        return {} if raw.nil? || raw.strip.empty?

        data = JSON.parse(raw)
        return {} unless data.is_a?(Hash)

        data.each_with_object({}) do |(k, exp), acc|
          exp_i = exp.to_i
          acc[k.to_s] = exp_i if exp_i > now
        end
      rescue JSON::ParserError
        {}
      end
    end
  end
end
