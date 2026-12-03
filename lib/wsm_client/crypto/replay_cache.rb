# frozen_string_literal: true

require "fileutils"
require "json"

module WsmClient
  module Crypto
    # Remembers request nonces and command ids so nothing is accepted twice.
    #
    # With a `path` the cache is a small JSON file guarded by flock, so every Puma worker
    # on the host shares it and a restart does not reopen the replay window. If the file
    # can't be written, it falls back to memory for that process.
    class ReplayCache
      TTL = 600
      MAX_ENTRIES = 5_000

      def initialize(path: nil, ttl: TTL)
        @path = path
        @ttl = ttl
        @mutex = Mutex.new
        @memory = {}
      end

      # Records `key` and returns true, or returns false if it was already recorded.
      def record_if_new(key, now: Time.now.to_i)
        @mutex.synchronize do
          return record(@memory, key.to_s, now) unless @path

          record_in_file(key.to_s, now)
        rescue SystemCallError, IOError
          record(@memory, key.to_s, now)
        end
      end

      private

      def record(entries, key, now)
        entries.delete_if { |_, expires_at| expires_at <= now }
        return false if entries.key?(key)

        entries[key] = now + @ttl
        entries.shift while entries.size > MAX_ENTRIES
        true
      end

      def record_in_file(key, now)
        FileUtils.mkdir_p(File.dirname(@path))
        File.open(@path, File::RDWR | File::CREAT, 0o600) do |file|
          file.flock(File::LOCK_EX)
          entries = parse(file.read)
          return false unless record(entries, key, now)

          file.rewind
          file.truncate(0)
          file.write(JSON.generate(entries))
          true
        end
      end

      def parse(raw)
        data = raw.to_s.empty? ? {} : JSON.parse(raw)
        data.is_a?(Hash) ? data.transform_values(&:to_i) : {}
      rescue JSON::ParserError
        {}
      end
    end
  end
end
