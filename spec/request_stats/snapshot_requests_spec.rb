# frozen_string_literal: true

require "spec_helper"
require "json"
require "rack/mock"

RSpec.describe "requests section of the snapshot" do
  let(:server_id) { "srv-requests-1" }
  let(:api_secret) { "requests-secret" }

  before do
    WsmClient.configure do |c|
      c.server_id = server_id
      c.api_secret = api_secret
    end
  end

  def get_snapshot
    path = "#{MOUNT_PATH}/snapshot"
    env = Rack::MockRequest.env_for(path, method: "GET", "REMOTE_ADDR" => "10.0.0.5")
    portal_headers(server_id: server_id, secret: api_secret, method: "GET", path: path).each do |k, v|
      env["HTTP_#{k.upcase.tr('-', '_')}"] = v
    end
    status, _headers, body = Rails.application.call(env)
    out = +""
    body.each { |part| out << part }
    [status, JSON.parse(out)]
  end

  it "reports app requests but not the portal's own polls" do
    ActiveSupport::Notifications.instrument("process_action.action_controller",
                                            controller: "HomeController", action: "index", method: "GET", status: 200) {}
    get_snapshot
    status, data = get_snapshot

    expect(status).to eq(200)
    requests = data["requests"]
    expect(requests).to include("enabled" => true, "slow_threshold_ms" => 1000)
    expect(requests["minutes"].sum { |m| m["count"] }).to eq(1)
    expect(requests["hours"].last["endpoints"].map { |e| e["name"] }).to eq(["HomeController#index"])
  end
end
