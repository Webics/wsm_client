# frozen_string_literal: true

require "json"

module WsmClient
  module Commands
    class HealthCheckHandler
      def initialize(snapshot_collector:)
        @snapshot_collector = snapshot_collector
      end

      def call(_action, params: {})
        force_deps = params["include_dependencies"] == true
        snapshot = @snapshot_collector.collect(force_dependencies: force_deps)
        {
          exit_code: 0,
          output: JSON.generate(
            database: snapshot[:database],
            delayed_job: snapshot[:delayed_job],
            health_checks: snapshot[:health_checks]
          ),
          timed_out: false
        }
      end
    end
  end
end
