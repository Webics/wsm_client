# frozen_string_literal: true

require "openssl"
require "securerandom"

module WsmClient
  module Crypto
    class HmacSigner
      def initialize(server_id:, api_secret:)
        @server_id = server_id.to_s
        @api_secret = api_secret.to_s
      end

      def headers_for(method:, path:, body:, timestamp: Time.now.to_i, nonce: SecureRandom.uuid)
        ts = timestamp.to_i.to_s
        canonical = canonical_string(method: method, path: path, timestamp: ts, nonce: nonce, body: body)
        signature = OpenSSL::HMAC.hexdigest("SHA256", @api_secret, canonical)

        {
          "X-WSM-Server-Id" => @server_id,
          "X-WSM-Timestamp" => ts,
          "X-WSM-Nonce" => nonce,
          "X-WSM-Signature" => signature
        }
      end

      def canonical_string(method:, path:, timestamp:, nonce:, body:)
        body_hash = OpenSSL::Digest::SHA256.hexdigest(body.to_s)
        [method.to_s.upcase, path.to_s, timestamp.to_s, nonce.to_s, body_hash].join("\n")
      end
    end
  end
end
