# frozen_string_literal: true

require "spec_helper"
require "fileutils"

RSpec.describe WsmClient::Commands::Dispatcher do
  let(:server_id) { "srv-test-1" }
  let(:keypair) { generate_ed25519_keypair }

  def build_dispatcher(app_root:, timeout: 5)
    config = WsmClient::Configuration.new
    config.server_id = server_id
    config.app_root = app_root
    config.rails_env = "staging"
    config.allow_remote_commands = true
    config.allowed_commands = %w[delayed_job:restart delayed_job:status health:check]
    config.public_keys = { "v1" => keypair[:public_key_b64] }
    config.command_timeout = timeout
    yield config if block_given?

    described_class.new(config: config, snapshot_collector: WsmClient::Collectors::Snapshot.new(config: config))
  end

  it "executes bin/delayed_job restart safely with array args and RAILS_ENV" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      script_path = File.join(bin_dir, "delayed_job")
      File.write(script_path, "#!/bin/sh\necho \"ENV=$RAILS_ENV ARGS=$*\"\n")
      File.chmod(0o755, script_path)

      dispatcher = build_dispatcher(app_root: dir)
      cmd = sign_command(
        private_key: keypair[:private_key],
        server_id: server_id,
        action: "delayed_job:restart",
        params: { "workers" => 2, "queues" => %w[default mailers] }
      )

      result = dispatcher.dispatch(cmd)
      expect(result.status).to eq("succeeded")
      expect(result.exit_code).to eq(0)
      expect(result.output).to eq("ENV=staging ARGS=-n 2 --queues=default,mailers restart")
    end
  end

  it "rejects malicious queue names containing shell metacharacters" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      script_path = File.join(bin_dir, "delayed_job")
      File.write(script_path, "#!/bin/sh\necho ok\n")
      File.chmod(0o755, script_path)

      dispatcher = build_dispatcher(app_root: dir)
      cmd = sign_command(
        private_key: keypair[:private_key],
        server_id: server_id,
        action: "delayed_job:restart",
        params: { "queues" => ["default; rm -rf /"] }
      )

      result = dispatcher.dispatch(cmd)
      expect(result.status).to eq("rejected")
      expect(result.output).to include("Invalid queue name")
    end
  end

  it "uses delayed_job_handler instead of bin/delayed_job when configured" do
    calls = []
    dispatcher = build_dispatcher(app_root: Dir.pwd) do |config|
      config.delayed_job_handler = lambda { |subcommand, params|
        calls << [subcommand, params]
        { output: "restarted via systemd" }
      }
    end

    cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "delayed_job:restart", params: { "workers" => 3 })
    result = dispatcher.dispatch(cmd)

    expect(result.status).to eq("succeeded")
    expect(result.output).to eq("restarted via systemd")
    expect(calls).to eq([["restart", { "workers" => 3 }]])
  end

  it "rejects commands that are not allowlisted" do
    dispatcher = build_dispatcher(app_root: Dir.pwd)
    cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "delayed_job:clear_failed")

    result = dispatcher.dispatch(cmd)
    expect(result.status).to eq("rejected")
    expect(result.output).to include("not_allowed")
  end

  it "enforces command timeout and terminates hanging processes" do
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      script_path = File.join(bin_dir, "delayed_job")
      File.write(script_path, "#!/bin/sh\nsleep 10\n")
      File.chmod(0o755, script_path)

      dispatcher = build_dispatcher(app_root: dir, timeout: 1)
      cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "delayed_job:restart")

      result = dispatcher.dispatch(cmd)
      expect(result.status).to eq("timed_out")
      expect(result.exit_code).to eq(124)
    end
  end
end
