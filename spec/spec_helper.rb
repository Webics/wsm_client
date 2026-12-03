# frozen_string_literal: true

require "openssl"
require "securerandom"
require "tmpdir"
require "logger"

require "rails"
require "action_controller/railtie"
require "wsm_client"

# Minimal host app that mounts the engine the way the install generator does, used by spec/engine_spec.rb.
MOUNT_PATH = "/hidden-ops-7f3k2"
WsmClient.configuration.mount_path = MOUNT_PATH

class DummyApp < Rails::Application
  config.root = Dir.mktmpdir("wsm_client_dummy")
  config.eager_load = false
  config.logger = Logger.new(File::NULL)
  config.secret_key_base = "x" * 64
  config.hosts.clear
  routes.append { mount WsmClient::Engine, at: WsmClient.mount_path if WsmClient.mount_path }
end
DummyApp.initialize!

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
    { private_key: priv, public_key_b64: [priv.raw_public_key].pack("m0") }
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
    cmd["signature"] = [private_key.sign(nil, msg)].pack("m0")
    cmd
  end

  # Headers the portal sends (see portal/app/services/servers/engine_client.rb).
  def portal_headers(server_id:, secret:, method:, path:, body: "", timestamp: Time.now.to_i, nonce: SecureRandom.uuid)
    canonical = WsmClient::Crypto::RequestVerifier.canonical_string(
      method: method, path: path, timestamp: timestamp.to_s, nonce: nonce, body: body
    )
    {
      "X-WSM-Server-Id" => server_id,
      "X-WSM-Timestamp" => timestamp.to_s,
      "X-WSM-Nonce" => nonce,
      "X-WSM-Signature" => WsmClient::Crypto::RequestVerifier.sign(secret, canonical)
    }
  end

  # Same headers as portal_headers, with the argument names used by request_verifier_spec.
  def sign_request_headers(server_id:, api_secret:, method:, path:, body: "", timestamp: Time.now.to_i, nonce: SecureRandom.uuid)
    portal_headers(server_id: server_id, secret: api_secret, method: method, path: path, body: body,
                   timestamp: timestamp, nonce: nonce)
  end
end

RSpec.configure do |config|
  config.include CryptoTestHelpers
end
