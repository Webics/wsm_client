# frozen_string_literal: true

module WsmClient
  module Collectors
    class Custom
      def initialize(checks:)
        @checks = checks
      end

      def collect
        @checks.each_with_object({}) do |(name, block), acc|
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result = block.call
          duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(2)

          acc[name] = normalize_result(result, duration_ms)
        rescue StandardError => e
          duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(2)
          acc[name] = {
            status: "critical",
            message: "#{e.class}: #{e.message}"[0, 300],
            duration_ms: duration_ms
          }
        end
      end

      private

      def normalize_result(result, duration_ms)
        case result
        when Hash
          h = result.transform_keys(&:to_sym)
          {
            status: (h[:status] || "ok").to_s,
            message: h[:message]&.to_s&.slice(0, 300),
            details: h[:details],
            duration_ms: duration_ms
          }.compact
        when true
          { status: "ok", duration_ms: duration_ms }
        when false
          { status: "critical", message: "Check returned false", duration_ms: duration_ms }
        else
          { status: "ok", message: result.to_s[0, 300], duration_ms: duration_ms }
        end
      end
    end
  end
end
