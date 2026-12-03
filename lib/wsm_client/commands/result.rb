# frozen_string_literal: true

require "time"

module WsmClient
  module Commands
    class Result
      MAX_OUTPUT_BYTES = 8_192

      attr_reader :command_id, :status, :exit_code, :output, :started_at, :completed_at, :duration_ms

      def initialize(command_id:, status:, exit_code: nil, output: nil, started_at: nil, completed_at: nil, duration_ms: nil)
        @command_id = command_id
        @status = status.to_s
        @exit_code = exit_code
        @output = truncate_output(output)
        @started_at = started_at
        @completed_at = completed_at
        @duration_ms = duration_ms
      end

      def to_h
        {
          command_id: @command_id,
          status: @status,
          exit_code: @exit_code,
          output: @output,
          started_at: @started_at&.utc&.iso8601,
          completed_at: @completed_at&.utc&.iso8601,
          duration_ms: @duration_ms
        }
      end

      private

      def truncate_output(raw)
        return nil if raw.nil?

        str = raw.to_s.encode("UTF-8", invalid: :replace, undef: :replace)
        return str if str.bytesize <= MAX_OUTPUT_BYTES

        "#{str.byteslice(0, MAX_OUTPUT_BYTES)}\n... [truncated]"
      end
    end
  end
end
