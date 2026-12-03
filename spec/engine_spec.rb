# frozen_string_literal: true

require "spec_helper"
require "json"
require "rack/mock"

RSpec.describe WsmClient::Engine do
  let(:server_id) { "srv-engine-1" }
  let(:api_secret) { "engine-super-secret" }
  let(:keypair) { generate_ed25519_keypair }

  before do
    WsmClient.configure do |c|
      c.server_id = server_id
      c.api_secret = api_secret
      c.public_keys = { "v1" => keypair[:public_key_b64] }
      c.allow_remote_commands = true
      c.allowed_commands = %w[health:check delayed_job:restart]
      c.allowed_portal_ips = ["10.0.0.0/8", "127.0.0.1"]
    end
  end

  def call(method, path, body: "", query: nil, remote_ip: "10.0.0.5", sign: true, headers: nil)
    headers ||= sign ? portal_headers(server_id: server_id, secret: api_secret, method: method, path: path, body: body) : {}
    env = Rack::MockRequest.env_for(
      [path, query].compact.join("?"),
      :method => method,
      :input => body,
      "REMOTE_ADDR" => remote_ip,
      "CONTENT_TYPE" => "application/json"
    )
    headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }
    status, _headers, response = Rails.application.call(env)
    body_str = +""
    response.each { |part| body_str << part }
    [status, body_str.empty? ? nil : JSON.parse(body_str)]
  end

  # Unauthenticated requests must be indistinguishable from a path that doesn't exist.
  def expect_not_found(status, data)
    expect(status).to eq(404)
    expect(data).to be_nil
  end

  it "serves the snapshot to signed portal requests from an allowed IP" do
    status, data = call("GET", "#{MOUNT_PATH}/snapshot")

    expect(status).to eq(200)
    expect(data["agent_version"]).to eq(WsmClient::VERSION)
    expect(data["system"]).to be_a(Hash)
    expect(data["capabilities"]).to eq("allow_remote_commands" => true, "allowed_commands" => %w[health:check delayed_job:restart])
    expect(data).not_to have_key("dependencies")
  end

  it "includes the Gemfile.lock inventory only when asked" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile.lock"), "GEM\n  specs:\n    rake (13.2.1)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  rake\n")
      WsmClient.configure { |c| c.app_root = dir }

      _, without = call("GET", "#{MOUNT_PATH}/snapshot")
      expect(without["dependencies_sha256"]).to match(/\A\h{64}\z/)
      expect(without).not_to have_key("dependencies")

      _, with = call("GET", "#{MOUNT_PATH}/snapshot", query: "include_dependencies=true")
      expect(with["dependencies"]["gems"].map { |g| g["name"] }).to eq(["rake"])
    end
  end

  it "answers every authentication failure with an empty 404" do
    expect_not_found(*call("GET", "#{MOUNT_PATH}/snapshot", remote_ip: "203.0.113.99"))
    expect_not_found(*call("GET", "#{MOUNT_PATH}/snapshot", sign: false))

    wrong = portal_headers(server_id: server_id, secret: "nope", method: "GET", path: "#{MOUNT_PATH}/snapshot")
    expect_not_found(*call("GET", "#{MOUNT_PATH}/snapshot", headers: wrong))

    stale = portal_headers(server_id: server_id, secret: api_secret, method: "GET", path: "#{MOUNT_PATH}/snapshot", timestamp: Time.now.to_i - 600)
    expect_not_found(*call("GET", "#{MOUNT_PATH}/snapshot", headers: stale))

    expect_not_found(*call("POST", "#{MOUNT_PATH}/commands", body: "{}", sign: false))
  end

  it "accepts the previous secret during rotation" do
    WsmClient.configure do |c|
      c.previous_api_secret = api_secret
      c.api_secret = "new-secret"
    end
    expect(call("GET", "#{MOUNT_PATH}/snapshot").first).to eq(200)
  end

  it "rejects replayed nonces" do
    headers = portal_headers(server_id: server_id, secret: api_secret, method: "GET", path: "#{MOUNT_PATH}/snapshot")
    expect(call("GET", "#{MOUNT_PATH}/snapshot", headers: headers).first).to eq(200)
    expect_not_found(*call("GET", "#{MOUNT_PATH}/snapshot", headers: headers))
  end

  it "executes Ed25519-signed commands" do
    cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "health:check")
    status, result = call("POST", "#{MOUNT_PATH}/commands", body: JSON.generate(cmd))

    expect(status).to eq(200)
    expect(result).to include("command_id" => cmd["command_id"], "status" => "succeeded", "exit_code" => 0)
  end

  it "rejects tampered commands with 403 even when the request HMAC is valid" do
    cmd = sign_command(private_key: keypair[:private_key], server_id: server_id, action: "health:check")
    cmd["action"] = "delayed_job:restart"
    status, result = call("POST", "#{MOUNT_PATH}/commands", body: JSON.generate(cmd))

    expect(status).to eq(403)
    expect(result["status"]).to eq("rejected")
    expect(result["output"]).to include("invalid_signature")
  end

  it "returns 400 for malformed JSON" do
    expect(call("POST", "#{MOUNT_PATH}/commands", body: "{nope").first).to eq(400)
  end
end
