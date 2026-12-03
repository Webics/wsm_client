# frozen_string_literal: true

require "base64"
require "openssl"
require "time"

module WsmClient
  module Crypto
    # Verifies Ed25519-signed commands issued by WSM.
    class CommandVerifier
      DOMAIN_SEPARATOR = "wsm-command-v1\n"
      REQUIRED_FIELDS = %w[command_id server_id action issued_at expires_at signature].freeze

      def initialize(server_id:, public_keys:, allowed_commands:, allow_remote_commands:, max_clock_skew: 60, replay_cache: nil)
        @server_id = server_id.to_s
        @public_keys = build_verifying_keys(public_keys)
        @allowed_commands = Array(allowed_commands).map(&:to_s)
        @allow_remote_commands = !!allow_remote_commands
        @max_clock_skew = max_clock_skew.to_i
        @replay_cache = replay_cache || ReplayCache.new
      end

      def verify!(command, now: Time.now.utc)
        raise CommandRejectedError.new("Remote commands are disabled on this server", reason: :disabled) unless @allow_remote_commands

        cmd = stringify_keys(command)
        validate_required_fields!(cmd)
        validate_server_id!(cmd["server_id"])
        validate_action!(cmd["action"])
        validate_timestamps!(cmd["issued_at"], cmd["expires_at"], now)
        verify_signature!(cmd)

        unless @replay_cache.record_if_new(cmd["command_id"], now: now.to_i)
          raise CommandRejectedError.new("Command #{cmd['command_id']} was already processed (replay rejected)", reason: :replayed)
        end

        cmd
      end

      def self.canonical_message(command)
        cmd = command.transform_keys(&:to_s)
        payload = {
          "action" => cmd["action"],
          "command_id" => cmd["command_id"],
          "expires_at" => cmd["expires_at"],
          "issued_at" => cmd["issued_at"],
          "params" => cmd["params"] || {},
          "server_id" => cmd["server_id"]
        }
        DOMAIN_SEPARATOR + CanonicalJson.dump(payload)
      end

      private

      def build_verifying_keys(keys_map)
        keys_map.each_with_object({}) do |(key_id, b64), acc|
          raw = Base64.strict_decode64(b64.to_s.strip)
          raise ConfigurationError, "Invalid Ed25519 public key length for #{key_id}" unless raw.bytesize == 32

          acc[key_id.to_s] = OpenSSL::PKey.new_raw_public_key("ED25519", raw)
        rescue ArgumentError, OpenSSL::PKey::PKeyError => e
          raise ConfigurationError, "Invalid Ed25519 public key '#{key_id}': #{e.message}"
        end
      end

      def stringify_keys(obj)
        raise CommandRejectedError.new("Command payload must be a Hash", reason: :malformed) unless obj.is_a?(Hash)

        obj.transform_keys(&:to_s)
      end

      def validate_required_fields!(cmd)
        missing = REQUIRED_FIELDS.select { |f| cmd[f].nil? || cmd[f].to_s.strip.empty? }
        return if missing.empty?

        raise CommandRejectedError.new("Missing required command fields: #{missing.join(', ')}", reason: :malformed)
      end

      def validate_server_id!(target_server_id)
        candidate = target_server_id.to_s
        matched = candidate.bytesize == @server_id.bytesize &&
                  OpenSSL.fixed_length_secure_compare(candidate, @server_id)
        return if matched

        raise CommandRejectedError.new("Command server_id does not match this server", reason: :server_mismatch)
      end

      def validate_action!(action)
        return if @allowed_commands.include?(action.to_s)

        raise CommandRejectedError.new("Command action '#{action}' is not in allowed_commands", reason: :not_allowed)
      end

      def validate_timestamps!(issued_at_str, expires_at_str, now)
        issued_at = Time.iso8601(issued_at_str.to_s)
        expires_at = Time.iso8601(expires_at_str.to_s)

        if expires_at <= now
          raise CommandRejectedError.new("Command expired at #{expires_at.iso8601}", reason: :expired)
        end

        if issued_at > now + @max_clock_skew
          raise CommandRejectedError.new("Command issued_at is too far in the future", reason: :invalid_timestamp)
        end
      rescue ArgumentError => e
        raise CommandRejectedError.new("Invalid command timestamp: #{e.message}", reason: :malformed)
      end

      def verify_signature!(cmd)
        raise CommandRejectedError.new("No Ed25519 public keys configured", reason: :no_keys) if @public_keys.empty?

        sig_bytes = Base64.strict_decode64(cmd["signature"].to_s)
        raise CommandRejectedError.new("Invalid Ed25519 signature length", reason: :invalid_signature) unless sig_bytes.bytesize == 64

        message = self.class.canonical_message(cmd)
        key_id = cmd["key_id"]&.to_s

        candidate_keys =
          if key_id && @public_keys.key?(key_id)
            [@public_keys[key_id]]
          else
            @public_keys.values
          end

        valid = candidate_keys.any? do |pkey|
          pkey.verify(nil, sig_bytes, message)
        rescue OpenSSL::PKey::PKeyError
          false
        end

        return if valid

        raise CommandRejectedError.new("Ed25519 command signature verification failed", reason: :invalid_signature)
      rescue ArgumentError
        raise CommandRejectedError.new("Malformed base64 signature", reason: :invalid_signature)
      end
    end
  end
end
