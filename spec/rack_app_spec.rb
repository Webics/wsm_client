# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"

RSpec.describe WsmClient::RackApp do
  let(:server_id) { "srv-engine-1" }
  let(:api_secret) { "engine-super-secret" }
  let(:keypair) { generate_ed25519_keypair }
  let(:signer) { WsmClient::Crypto::HmacSigner.new(server_id: server_id, api_secret: api_secret) }
  let(:mount_path) { "/internal/monitor" }
  let(:app) { described_class.new(mount_path: mount_path) }

  before do
    WsmClient.configure do |c|
      c.server_id = server_id
      c.api_secret = api_secret
      c.public_keys = { "v1" => keypair[:public_key_b64] }
      c.allow_remote_commands = true
      c.allowed_commands = %w[health:check delayed_job:restart]
      c.allowed_ips = ["10.0.0.0/8", "127.0.0.1"]
      c.logger = Logger.new(File::NULL)
    end
  end

  def build_env(method:, path:, script_name: "", query: "", body: "", remote_ip: "10.0.0.5",
                forwarded_for: nil, sign: true)
    full_path = "#{script_name}#{path}"
    env = {
      "REQUEST_METHOD" => method,
      "SCRIPT_NAME" => script_name,
      "PATH_INFO" => path,
      "QUERY_STRING" => query,
      "REMOTE_ADDR" => remote_ip,
      "rack.input" => StringIO.new(body)
    }
    env["HTTP_X_FORWARDED_FOR"] = forwarded_for if forwarded_for

    if sign
      headers = signer.headers_for(method: method, path: full_path, body: body)
      env["HTTP_X_WSM_SERVER_ID"] = headers["X-WSM-Server-Id"]
      env["HTTP_X_WSM_TIMESTAMP"] = headers["X-WSM-Timestamp"]
      env["HTTP_X_WSM_NONCE"] = headers["X-WSM-Nonce"]
      env["HTTP_X_WSM_SIGNATURE"] = headers["X-WSM-Signature"]
    end

    env
  end

  it "requires an explicit non-root mount_path" do
    expect { described_class.new }.to raise_error(ArgumentError)
    expect { described_class.new(mount_path: "") }.to raise_error(ArgumentError)
    expect { described_class.new(mount_path: "/") }.to raise_error(ArgumentError)
  end

  it "serves /snapshot under the configured mount_path without parsing dependencies by default" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile.lock"), "GEM\n  specs:\n    rake (13.2.1)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  rake\n")
      WsmClient.configure do |c|
        c.app_root = dir
        c.server_id = server_id
        c.api_secret = api_secret
        c.allowed_ips = ["10.0.0.0/8"]
      end

      status, _headers, body_parts = app.call(build_env(method: "GET", path: "#{mount_path}/snapshot"))
      expect(status).to eq(200)
      data = JSON.parse(body_parts.join)
      expect(data["agent_version"]).to eq(WsmClient::VERSION)
      expect(data["system"]).to be_a(Hash)
      expect(data["dependencies_sha256"]).not_to be_nil
      expect(data).not_to have_key("dependencies")
    end
  end

  it "supports mounting via Rack::URLMap (SCRIPT_NAME + PATH_INFO)" do
    status, _headers, body_parts = app.call(
      build_env(method: "GET", script_name: mount_path, path: "/snapshot")
    )
    expect(status).to eq(200)
    expect(JSON.parse(body_parts.join)["agent_version"]).to eq(WsmClient::VERSION)
  end

  it "returns 404 for paths outside the configured mount_path" do
    status, = app.call(build_env(method: "GET", path: "/_wsm/snapshot"))
    expect(status).to eq(404)
  end

  it "rejects requests from IPs outside allowed_ips and ignores spoofed X-Forwarded-For by default" do
    status, _headers, body_parts = app.call(
      build_env(
        method: "GET",
        path: "#{mount_path}/snapshot",
        remote_ip: "203.0.113.99",
        forwarded_for: "10.0.0.5"
      )
    )
    expect(status).to eq(401)
    expect(JSON.parse(body_parts.join)["error"]).to include("allowed_portal_ips")
  end

  it "rejects unsigned requests and replayed nonces" do
    status, = app.call(build_env(method: "GET", path: "#{mount_path}/snapshot", sign: false))
    expect(status).to eq(401)

    env = build_env(method: "GET", path: "#{mount_path}/snapshot")
    first_status, = app.call(env)
    expect(first_status).to eq(200)

    env["rack.input"] = StringIO.new("")
    replay_status, _h, replay_body = app.call(env)
    expect(replay_status).to eq(401)
    expect(JSON.parse(replay_body.join)["error"]).to include("Replayed")
  end

  it "executes Ed25519-signed commands on POST /commands" do
    cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "health:check")
    body = JSON.generate(cmd)
    status, _h, body_parts = app.call(build_env(method: "POST", path: "#{mount_path}/commands", body: body))

    expect(status).to eq(200)
    result = JSON.parse(body_parts.join)
    expect(result["status"]).to eq("succeeded")
    expect(result["exit_code"]).to eq(0)
  end

  it "rejects tampered commands with 403 even if the HTTP HMAC is valid" do
    cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "health:check")
    cmd["action"] = "delayed_job:restart"
    body = JSON.generate(cmd)
    status, _h, body_parts = app.call(build_env(method: "POST", path: "#{mount_path}/commands", body: body))

    expect(status).to eq(403)
    result = JSON.parse(body_parts.join)
    expect(result["status"]).to eq("rejected")
    expect(result["output"]).to include("invalid_signature")
  end
end
