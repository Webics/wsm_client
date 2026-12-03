# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Crypto::CommandVerifier do
  let(:server_id) { "server-uuid-1" }
  let(:keypair_v1) { generate_ed25519_keypair }
  let(:keypair_v2) { generate_ed25519_keypair }
  let(:replay_cache) { WsmClient::Crypto::ReplayCache.new }

  subject(:verifier) do
    described_class.new(
      server_id: server_id,
      public_keys: { "v1" => keypair_v1[:public_key_b64], "v2" => keypair_v2[:public_key_b64] },
      allowed_commands: %w[delayed_job:restart delayed_job:status health:check],
      allow_remote_commands: true,
      replay_cache: replay_cache
    )
  end

  it "accepts a valid Ed25519-signed command" do
    cmd = sign_command(private_key: keypair_v1[:private_key], server_id: server_id, action: "delayed_job:restart")
    verified = verifier.verify!(cmd)
    expect(verified["action"]).to eq("delayed_job:restart")
  end

  it "supports zero-downtime key rotation across multiple public keys" do
    cmd = sign_command(private_key: keypair_v2[:private_key], server_id: server_id, action: "delayed_job:status", key_id: "v2")
    expect(verifier.verify!(cmd)["action"]).to eq("delayed_job:status")
  end

  it "rejects commands with tampered payloads" do
    cmd = sign_command(private_key: keypair_v1[:private_key], server_id: server_id, action: "delayed_job:status")
    cmd["action"] = "delayed_job:restart"

    expect { verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:invalid_signature)
    end
  end

  it "rejects commands signed by an unknown key" do
    attacker = generate_ed25519_keypair
    cmd = sign_command(private_key: attacker[:private_key], server_id: server_id, action: "delayed_job:restart")

    expect { verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:invalid_signature)
    end
  end

  it "rejects commands targeting a different server_id" do
    cmd = sign_command(private_key: keypair_v1[:private_key], server_id: "other-server", action: "delayed_job:restart")

    expect { verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:server_mismatch)
    end
  end

  it "rejects non-allowlisted actions even when validly signed" do
    cmd = sign_command(private_key: keypair_v1[:private_key], server_id: server_id, action: "system:shell")

    expect { verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:not_allowed)
    end
  end

  it "rejects expired commands" do
    cmd = sign_command(
      private_key: keypair_v1[:private_key],
      server_id: server_id,
      action: "delayed_job:restart",
      issued_at: Time.now.utc - 300,
      expires_at: Time.now.utc - 10
    )

    expect { verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:expired)
    end
  end

  it "rejects replayed command_ids" do
    cmd = sign_command(private_key: keypair_v1[:private_key], server_id: server_id, action: "delayed_job:restart")
    verifier.verify!(cmd)

    expect { verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:replayed)
    end
  end

  it "rejects all commands when allow_remote_commands is false" do
    disabled_verifier = described_class.new(
      server_id: server_id,
      public_keys: { "v1" => keypair_v1[:public_key_b64] },
      allowed_commands: %w[delayed_job:restart],
      allow_remote_commands: false
    )
    cmd = sign_command(private_key: keypair_v1[:private_key], server_id: server_id, action: "delayed_job:restart")

    expect { disabled_verifier.verify!(cmd) }.to raise_error(WsmClient::CommandRejectedError) do |err|
      expect(err.reason).to eq(:disabled)
    end
  end
end
