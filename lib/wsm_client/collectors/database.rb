# frozen_string_literal: true

module WsmClient
  module Collectors
    class Database
      def collect
        unless defined?(::ActiveRecord::Base)
          return { status: "not_loaded" }
        end

        pool = ::ActiveRecord::Base.connection_pool
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        pool.with_connection { |conn| conn.select_value("SELECT 1") }
        latency_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(2)

        stat = pool.stat
        {
          status: "healthy",
          adapter: ::ActiveRecord::Base.connection_db_config.adapter,
          latency_ms: latency_ms,
          pool: {
            size: stat[:size],
            connections: stat[:connections],
            busy: stat[:busy],
            dead: stat[:dead],
            idle: stat[:idle],
            waiting: stat[:waiting]
          }
        }
      rescue StandardError => e
        {
          status: "unhealthy",
          error: "#{e.class}: #{e.message}"[0, 300]
        }
      end
    end
  end
end
