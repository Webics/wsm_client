# frozen_string_literal: true

require "ipaddr"
require "openssl"

module WsmClient
  module Crypto
    # Authenticates portal requests to the mounted engine:
    #   1. optional portal IP / CIDR allowlist
    #   2. server id match
    #   3. timestamp within ±max_clock_skew
    #   4. HMAC-SHA256 over the canonical request (current or previous secret)
    #   5. nonce never seen before
    class RequestVerifier
      HEADERS = %w[X-WSM-Server-Id X-WSM-Timestamp X-WSM-Nonce X-WSM-Signature].freeze

      # "METHOD\nPATH\nTIMESTAMP\nNONCE\nSHA256(BODY)"
      def self.canonical_string(method:, path:, timestamp:, nonce:, body:)
        [method.to_s.upcase, path, timestamp, nonce, OpenSSL::Digest::SHA256.hexdigest(body.to_s)].join("\n")
      end

      def self.sign(secret, canonical)
        OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, canonical)
      end

      def initialize(config:, replay_cache: ReplayCache.new)
        @config = config
        @replay_cache = replay_cache
      end

      # `headers` responds to [] with the X-WSM-* header names (e.g. ActionDispatch::Http::Headers).
      def verify!(method:, path:, body:, headers:, remote_ip: nil, now: Time.now.to_i)
        verify_ip!(remote_ip)

        server_id, timestamp, nonce, signature = HEADERS.map { |h| headers[h].to_s.strip }
        raise AuthenticationError, "Missing authentication headers" if [server_id, timestamp, nonce, signature].any?(&:empty?)
        raise AuthenticationError, "Server ID mismatch" unless secure_equal?(server_id, @config.server_id.to_s)

        ts = Integer(timestamp, exception: false)
        raise AuthenticationError, "Invalid timestamp header" unless ts

        drift = (now - ts).abs
        raise AuthenticationError, "Request timestamp outside allowed window (#{drift}s drift)" if drift > @config.max_clock_skew

        secrets = [@config.api_secret, @config.previous_api_secret].map(&:to_s).reject(&:empty?)
        raise AuthenticationError, "No api_secret configured" if secrets.empty?

        canonical = self.class.canonical_string(method: method, path: path, timestamp: timestamp, nonce: nonce, body: body)
        unless secrets.any? { |secret| secure_equal?(self.class.sign(secret, canonical), signature) }
          raise AuthenticationError, "Invalid HMAC signature"
        end

        raise AuthenticationError, "Replayed request nonce" unless @replay_cache.record_if_new("req:#{nonce}", now: now)

        true
      end

      private

      def verify_ip!(remote_ip)
        allowed = @config.normalized_allowed_portal_ips
        return if allowed.empty?

        client = IPAddr.new(remote_ip.to_s)
        permitted = allowed.any? do |cidr|
          IPAddr.new(cidr).include?(client)
        rescue IPAddr::Error
          false
        end
        raise AuthenticationError, "Client IP #{remote_ip} is not in allowed_portal_ips" unless permitted
      rescue IPAddr::Error
        raise AuthenticationError, "Invalid client IP address"
      end

      def secure_equal?(a, b)
        !b.empty? && a.bytesize == b.bytesize && OpenSSL.fixed_length_secure_compare(a, b)
      end
    end
  end
end
