# frozen_string_literal: true

require "wsm_client"
require "base64"
require "openssl"
require "securerandom"
require "tmpdir"

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.before do
    WsmClient.reset_configuration!
  end
end

module CryptoTestHelpers
  def generate_ed25519_keypair
    priv = OpenSSL::PKey.generate_key("ED25519")
    {
      private_key: priv,
      public_key_b64: Base64.strict_encode64(priv.raw_public_key)
    }
  end

  def sign_command(private_key:, server_id:, action:, params: {}, command_id: SecureRandom.uuid,
                   issued_at: Time.now.utc, expires_at: Time.now.utc + 120, key_id: "v1")
    cmd = {
      "command_id" => command_id,
      "server_id" => server_id,
      "action" => action,
      "params" => params,
      "issued_at" => issued_at.utc.iso8601,
      "expires_at" => expires_at.utc.iso8601,
      "key_id" => key_id
    }
    msg = WsmClient::Crypto::CommandVerifier.canonical_message(cmd)
    cmd["signature"] = Base64.strict_encode64(private_key.sign(nil, msg))
    cmd
  end
end

RSpec.configure do |config|
  config.include CryptoTestHelpers
end
