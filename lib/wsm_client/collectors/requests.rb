# frozen_string_literal: true

module WsmClient
  module Collectors
    # The snapshot's "requests" section: request timings per minute, slowest endpoints and
    # grouped exceptions per hour (see RequestStats::Store).
    class Requests
      def initialize(config:)
        @config = config
      end

      def collect
        return { enabled: false } unless @config.track_requests?

        { enabled: true, slow_threshold_ms: @config.slow_request_ms }.merge(WsmClient.request_stats.report)
      rescue StandardError => e
        { enabled: true, error: "#{e.class}: #{e.message}"[0, 300] }
      end
    end
  end
end
