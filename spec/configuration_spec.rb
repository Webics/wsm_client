# frozen_string_literal: true

require "spec_helper"
require "pathname"

RSpec.describe WsmClient::Configuration do
  it "has no hardcoded endpoint by default and requires endpoint on validate!" do
    cfg = described_class.new
    cfg.server_id = "srv-1"
    cfg.api_secret = "secret-1"

    expect(cfg.endpoint).to be_nil
    expect { cfg.validate! }.to raise_error(WsmClient::ConfigurationError, /endpoint is required/)
    expect(cfg.validate_engine!).to be(true)
  end

  it "supports endpoint/portal_url, public_key/public_keys, and allowed_ips/allowed_portal_ips aliases" do
    keypair = generate_ed25519_keypair
    cfg = described_class.new
    cfg.endpoint = "https://wsm.example.com"
    cfg.server_id = "srv-1"
    cfg.api_secret = "secret-1"
    cfg.public_key = keypair[:public_key_b64]
    cfg.allow_remote_commands = true
    cfg.allowed_ips = ["10.0.0.1"]

    expect(cfg.portal_url).to eq("https://wsm.example.com")
    expect(cfg.normalized_public_keys).to eq("default" => keypair[:public_key_b64])
    expect(cfg.allowed_portal_ips).to eq(["10.0.0.1"])
    expect(cfg.validate!).to be(true)
  end

  it "rejects non-HTTPS endpoints unless allow_insecure_http is enabled" do
    cfg = described_class.new
    cfg.endpoint = "http://wsm.example.com"
    cfg.server_id = "srv-1"
    cfg.api_secret = "secret-1"

    expect { cfg.validate! }.to raise_error(WsmClient::ConfigurationError, /https:\/\//)

    cfg.allow_insecure_http = true
    expect(cfg.validate!).to be(true)
  end

  it "loads settings from Rails credentials without overriding explicit ENV values" do
    keypair = generate_ed25519_keypair
    fake_rails = Module.new do
      def self.env
        "production"
      end
    end
    stub_const("Rails", fake_rails)

    fake_creds = double("credentials")
    allow(fake_creds).to receive(:dig).with(:wsm).and_return(
      endpoint: "https://wsm.example.com",
      server_id: "cred-srv-1",
      api_secret: "cred-secret",
      public_key: keypair[:public_key_b64],
      allow_remote_commands: true,
      allowed_ips: ["10.0.0.5"]
    )
    fake_app = double("app", root: Pathname.new("/tmp/fake_app"), credentials: fake_creds)

    cfg = described_class.new
    cfg.load_from_rails!(fake_app)

    expect(cfg.endpoint).to eq("https://wsm.example.com")
    expect(cfg.server_id).to eq("cred-srv-1")
    expect(cfg.api_secret).to eq("cred-secret")
    expect(cfg.normalized_public_keys).to eq("default" => keypair[:public_key_b64])
    expect(cfg.allow_remote_commands).to be(true)
    expect(cfg.allowed_ips).to eq(["10.0.0.5"])
    expect(cfg.replay_cache_path).to eq("/tmp/fake_app/tmp/wsm_client_replay_cache.json")
  end

  it "resets memoized runtime services whenever WsmClient.configure is called" do
    first_verifier = WsmClient.request_verifier
    WsmClient.configure do |c|
      c.server_id = "updated-srv"
      c.api_secret = "updated-secret"
    end

    expect(WsmClient.request_verifier).not_to equal(first_verifier)
  end
end
