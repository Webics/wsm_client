# frozen_string_literal: true

require "spec_helper"
require "json"
require "rack/mock"

RSpec.describe "GET <mount_path>/database_health" do
  let(:server_id) { "srv-dbh-1" }
  let(:api_secret) { "dbh-secret" }
  let(:path) { "#{MOUNT_PATH}/database_health" }

  before do
    WsmClient.configure do |c|
      c.server_id = server_id
      c.api_secret = api_secret
    end
  end

  def get(headers)
    env = Rack::MockRequest.env_for(path, :method => "GET", "REMOTE_ADDR" => "10.0.0.5")
    headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }
    status, _headers, response = Rails.application.call(env)
    body = +""
    response.each { |part| body << part }
    [status, body]
  end

  it "answers a signed request with the database health payload" do
    status, body = get(portal_headers(server_id: server_id, secret: api_secret, method: "GET", path: path))

    expect(status).to eq(200)
    # The dummy app has no ActiveRecord.
    expect(JSON.parse(body)).to eq("status" => "not_loaded")
  end

  it "looks like a missing route without a valid signature" do
    status, body = get(portal_headers(server_id: server_id, secret: "wrong", method: "GET", path: path))

    expect(status).to eq(404)
    expect(body).to be_empty
  end

  it "passes the backup settings to the collector" do
    WsmClient.configure do |c|
      c.database_backup_path = "/var/backups/app/*.dump"
      c.database_backup_check = -> { nil }
    end

    collector = WsmClient.database_health_collector
    expect(collector.instance_variable_get(:@backup_path)).to eq("/var/backups/app/*.dump")
    expect(collector.instance_variable_get(:@backup_check)).to be_a(Proc)
  end
end
