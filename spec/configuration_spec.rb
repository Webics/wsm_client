# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Configuration do
  it "reads WSM_* environment variables" do
    config = described_class.new(env: {
      "WSM_SERVER_ID" => "srv-1",
      "WSM_API_SECRET" => "s3cret",
      "WSM_PUBLIC_KEYS" => "v1:AAAA,v2:BBBB",
      "WSM_ALLOWED_PORTAL_IPS" => "10.0.0.0/8, 192.168.1.1",
      "WSM_ALLOW_REMOTE_COMMANDS" => "true"
    })

    expect(config.server_id).to eq("srv-1")
    expect(config.normalized_public_keys).to eq("v1" => "AAAA", "v2" => "BBBB")
    expect(config.normalized_allowed_portal_ips).to eq(["10.0.0.0/8", "192.168.1.1"])
    expect(config.allow_remote_commands?).to be(true)
  end

  it "has safe defaults" do
    config = described_class.new(env: {})

    expect(config.allow_remote_commands?).to be(false)
    expect(config.normalized_allowed_commands).to eq(%w[health:check delayed_job:status delayed_job:restart])
    expect(config.normalized_public_keys).to eq({})
  end

  it "fills only unset values from Rails credentials" do
    config = described_class.new(env: { "WSM_SERVER_ID" => "from-env", "WSM_ALLOW_REMOTE_COMMANDS" => "false" })
    config.fill_blanks_from(
      server_id: "from-creds",
      api_secret: "creds-secret",
      public_key: "KEY",
      allow_remote_commands: true,
      unknown_setting: "ignored"
    )

    expect(config.server_id).to eq("from-env")
    expect(config.api_secret).to eq("creds-secret")
    expect(config.normalized_public_keys).to eq("key_0" => "KEY")
    expect(config.allow_remote_commands?).to be(false)
  end

  it "picks up defaults from the host Rails app" do
    expect(WsmClient::Engine.config).to be_a(Rails::Engine::Configuration)
    config = described_class.new(env: {})
    config.apply_rails_defaults(Rails.application)

    expect(config.app_root).to eq(Rails.root.to_s)
    expect(config.replay_cache_path).to eq(Rails.root.join("tmp", "wsm_client_replay_cache.json").to_s)
  end
end
