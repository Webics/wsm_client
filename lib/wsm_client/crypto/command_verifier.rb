# frozen_string_literal: true

require "openssl"
require "time"

module WsmClient
  module Crypto
    # Verifies Ed25519-signed commands issued by the portal.
    class CommandVerifier
      DOMAIN_SEPARATOR = "wsm-command-v1\n"
      REQUIRED_FIELDS = %w[command_id server_id action issued_at expires_at signature].freeze
      SIGNED_FIELDS = %w[action command_id expires_at issued_at params server_id].freeze

      def self.canonical_message(command)
        cmd = command.transform_keys(&:to_s)
        payload = SIGNED_FIELDS.to_h { |f| [f, cmd[f]] }
        payload["params"] ||= {}
        DOMAIN_SEPARATOR + CanonicalJson.dump(payload)
      end

      def initialize(server_id:, public_keys:, allowed_commands:, allow_remote_commands:, max_clock_skew: 60, replay_cache: ReplayCache.new)
        @server_id = server_id.to_s
        @public_keys = build_verifying_keys(public_keys)
        @allowed_commands = Array(allowed_commands).map(&:to_s)
        @allow_remote_commands = allow_remote_commands == true
        @max_clock_skew = max_clock_skew.to_i
        @replay_cache = replay_cache
      end

      def verify!(command, now: Time.now.utc)
        reject!(:disabled, "Remote commands are disabled on this server") unless @allow_remote_commands
        reject!(:malformed, "Command payload must be a Hash") unless command.is_a?(Hash)

        cmd = command.transform_keys(&:to_s)
        missing = REQUIRED_FIELDS.select { |f| cmd[f].to_s.strip.empty? }
        reject!(:malformed, "Missing required command fields: #{missing.join(', ')}") if missing.any?

        target = cmd["server_id"].to_s
        unless target.bytesize == @server_id.bytesize && OpenSSL.fixed_length_secure_compare(target, @server_id)
          reject!(:server_mismatch, "Command server_id does not match this server")
        end

        reject!(:not_allowed, "Command action '#{cmd['action']}' is not in allowed_commands") unless @allowed_commands.include?(cmd["action"].to_s)

        verify_timestamps!(cmd, now)
        verify_signature!(cmd)

        unless @replay_cache.record_if_new("cmd:#{cmd['command_id']}", now: now.to_i)
          reject!(:replayed, "Command #{cmd['command_id']} was already processed (replay rejected)")
        end

        cmd
      end

      private

      def reject!(reason, message)
        raise CommandRejectedError.new(message, reason: reason)
      end

      def build_verifying_keys(keys)
        keys.to_h do |key_id, b64|
          raw = decode64(b64)
          raise ArgumentError, "expected 32 bytes, got #{raw.bytesize}" unless raw.bytesize == 32

          [key_id.to_s, OpenSSL::PKey.new_raw_public_key("ED25519", raw)]
        rescue ArgumentError, OpenSSL::PKey::PKeyError => e
          raise ConfigurationError, "Invalid Ed25519 public key '#{key_id}': #{e.message}"
        end
      end

      def verify_timestamps!(cmd, now)
        issued_at = Time.iso8601(cmd["issued_at"].to_s)
        expires_at = Time.iso8601(cmd["expires_at"].to_s)
        reject!(:expired, "Command expired at #{expires_at.iso8601}") if expires_at <= now
        reject!(:invalid_timestamp, "Command issued_at is too far in the future") if issued_at > now + @max_clock_skew
      rescue ArgumentError => e
        reject!(:malformed, "Invalid command timestamp: #{e.message}")
      end

      def verify_signature!(cmd)
        reject!(:no_keys, "No Ed25519 public keys configured") if @public_keys.empty?

        signature = decode64(cmd["signature"])
        reject!(:invalid_signature, "Invalid Ed25519 signature length") unless signature.bytesize == 64

        message = self.class.canonical_message(cmd)
        candidates = @public_keys.key?(cmd["key_id"].to_s) ? [@public_keys[cmd["key_id"].to_s]] : @public_keys.values
        valid = candidates.any? do |key|
          key.verify(nil, signature, message)
        rescue OpenSSL::PKey::PKeyError
          false
        end

        reject!(:invalid_signature, "Ed25519 command signature verification failed") unless valid
      rescue ArgumentError
        reject!(:invalid_signature, "Malformed base64 signature")
      end

      # Strict Base64 decode without the base64 gem.
      def decode64(value)
        value.to_s.strip.unpack1("m0")
      end
    end
  end
end
