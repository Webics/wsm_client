# frozen_string_literal: true

module WsmClient
  class Error < StandardError; end
  class ConfigurationError < Error; end
  class TransportError < Error; end
  class AuthenticationError < Error; end

  class CommandRejectedError < Error
    attr_reader :reason

    def initialize(message, reason: :rejected)
      @reason = reason
      super(message)
    end
  end

  class CommandTimeoutError < Error; end
end
