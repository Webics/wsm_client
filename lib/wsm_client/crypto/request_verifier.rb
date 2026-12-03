# frozen_string_literal: true

require "ipaddr"
require "openssl"

module WsmClient
  module Crypto
    # Verifies inbound WSM -> Mounted Engine requests using:
    # 1. Optional WSM server IP / CIDR allowlist
    # 2. Server ID match (constant-time)
    # 3. Timestamp drift check (±max_clock_skew seconds)
    # 4. HMAC-SHA256 signature verification (supports dual-secret rotation)
    # 5. Nonce replay cache rejection
    class RequestVerifier
      def initialize(config:, replay_cache: nil)
        @config = config
        @replay_cache = replay_cache || ReplayCache.new(ttl: 180)
      end

      def verify!(method:, path:, body:, headers:, remote_ip: nil, now: Time.now.to_i)
        verify_ip_allowlist!(remote_ip)

        norm_headers = normalize_headers(headers)
        server_id = norm_headers["x-wsm-server-id"].to_s.strip
        timestamp_str = norm_headers["x-wsm-timestamp"].to_s.strip
        nonce = norm_headers["x-wsm-nonce"].to_s.strip
        signature = norm_headers["x-wsm-signature"].to_s.strip

        if server_id.empty? || timestamp_str.empty? || nonce.empty? || signature.empty?
          raise AuthenticationError, "Missing WSM authentication headers"
        end

        expected_id = @config.server_id.to_s
        if expected_id.empty? || server_id.bytesize != expected_id.bytesize ||
           !OpenSSL.fixed_length_secure_compare(server_id, expected_id)
          raise AuthenticationError, "Server ID mismatch"
        end

        timestamp = Integer(timestamp_str, exception: false)
        raise AuthenticationError, "Invalid timestamp header" unless timestamp

        drift = (now - timestamp).abs
        if drift > @config.max_clock_skew
          raise AuthenticationError, "Request timestamp outside allowed window (#{drift}s drift)"
        end

        canonical = build_canonical(
          method: method,
          path: path,
          timestamp: timestamp_str,
          nonce: nonce,
          body: body.to_s
        )

        secrets = [@config.api_secret, @config.previous_api_secret].compact.map(&:to_s).reject(&:empty?)
        raise AuthenticationError, "No api_secret configured on client" if secrets.empty?

        matched = secrets.any? do |secret|
          expected = OpenSSL::HMAC.hexdigest("SHA256", secret, canonical)
          expected.bytesize == signature.bytesize &&
            OpenSSL.fixed_length_secure_compare(expected, signature)
        end

        raise AuthenticationError, "Invalid HMAC signature" unless matched

        unless @replay_cache.record_if_new("req:#{nonce}", now: now)
          raise AuthenticationError, "Replayed request nonce"
        end

        true
      end

      private

      def verify_ip_allowlist!(remote_ip)
        allowed = Array(@config.allowed_portal_ips).map(&:to_s).map(&:strip).reject(&:empty?)
        return if allowed.empty?
        raise AuthenticationError, "Could not determine client IP for allowlist check" if remote_ip.nil? || remote_ip.to_s.empty?

        client = IPAddr.new(remote_ip.to_s)
        permitted = allowed.any? do |cidr|
          IPAddr.new(cidr).include?(client)
        rescue IPAddr::InvalidAddressError
          false
        end

        raise AuthenticationError, "Client IP #{remote_ip} is not in allowed_portal_ips" unless permitted
      rescue IPAddr::InvalidAddressError
        raise AuthenticationError, "Invalid client IP address"
      end

      def normalize_headers(headers)
        headers.each_with_object({}) { |(k, v), acc| acc[k.to_s.downcase.tr("_", "-")] = v }
      end

      def build_canonical(method:, path:, timestamp:, nonce:, body:)
        body_hash = OpenSSL::Digest::SHA256.hexdigest(body)
        [method.to_s.upcase, path.to_s, timestamp.to_s, nonce.to_s, body_hash].join("\n")
      end
    end
  end
end
