# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Daemon do
  let(:keypair) { generate_ed25519_keypair }
  let(:config) do
    WsmClient::Configuration.new.tap do |c|
      c.endpoint = "https://wsm.example.com"
      c.server_id = "srv-1"
      c.api_secret = "secret"
      c.public_keys = { "v1" => keypair[:public_key_b64] }
      c.allow_remote_commands = true
      c.heartbeat_interval = 15
      c.logger = Logger.new(File::NULL)
    end
  end

  it "sends heartbeats, deduplicates dependencies, and reports signed command results" do
    fake_client = instance_double(WsmClient::Client)
    cmd = sign_command(private_key: keypair[:private_key], server_id: "srv-1", action: "health:check")

    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile.lock"), "GEM\n  specs:\n    rake (13.2.1)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  rake\n")
      config.app_root = dir

      expect(fake_client).to receive(:post_heartbeat) do |payload|
        expect(payload[:dependencies]).not_to be_nil
        { "status" => "ok", "commands" => [cmd], "request_dependencies" => false }
      end.ordered

      expect(fake_client).to receive(:post_command_result).with(
        cmd["command_id"],
        hash_including(command_id: cmd["command_id"], status: "succeeded", exit_code: 0)
      ).ordered

      # Second heartbeat should omit dependencies since SHA didn't change
      expect(fake_client).to receive(:post_heartbeat) do |payload|
        expect(payload[:dependencies]).to be_nil
        expect(payload[:dependencies_sha256]).not_to be_nil
        { "status" => "ok", "commands" => [], "request_dependencies" => true }
      end.ordered

      # Third heartbeat re-includes dependencies because WSM asked for them
      expect(fake_client).to receive(:post_heartbeat) do |payload|
        expect(payload[:dependencies]).not_to be_nil
        { "status" => "ok", "commands" => [] }
      end.ordered

      daemon = described_class.new(config: config, client: fake_client)
      expect(daemon.run_once).to eq(15)
      expect(daemon.run_once).to eq(15)
      expect(daemon.run_once).to eq(15)
    end
  end
end
