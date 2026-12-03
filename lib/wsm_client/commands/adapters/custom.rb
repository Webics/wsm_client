# frozen_string_literal: true

module WsmClient
  module Commands
    module Adapters
      # Allows a server to supply a custom Ruby proc for managing Delayed Job
      # (e.g., triggering a custom supervisor script).
      class Custom
        def initialize(handler:)
          raise ConfigurationError, "delayed_job_custom_handler must respond to #call" unless handler.respond_to?(:call)

          @handler = handler
        end

        def execute(subcommand, params: {})
          result = @handler.call(subcommand.to_s, params)
          case result
          when Hash
            {
              exit_code: result[:exit_code] || result["exit_code"] || 0,
              output: (result[:output] || result["output"]).to_s,
              timed_out: !!(result[:timed_out] || result["timed_out"])
            }
          when true
            { exit_code: 0, output: "Custom handler succeeded for #{subcommand}", timed_out: false }
          when false
            { exit_code: 1, output: "Custom handler returned false for #{subcommand}", timed_out: false }
          else
            { exit_code: 0, output: result.to_s, timed_out: false }
          end
        end
      end
    end
  end
end
