# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Crypto::RequestVerifier do
  let(:config) do
    WsmClient::Configuration.new.tap do |c|
      c.server_id = "srv-123"
      c.api_secret = "primary-secret"
      c.previous_api_secret = "old-secret"
      c.allowed_portal_ips = ["10.0.0.0/8"]
    end
  end

  subject(:verifier) { described_class.new(config: config) }

  it "accepts validly signed requests with primary or previous_api_secret" do
    headers = sign_request_headers(
      server_id: "srv-123",
      api_secret: "primary-secret",
      method: "GET",
      path: "/internal/status/snapshot"
    )
    expect(
      verifier.verify!(method: "GET", path: "/internal/status/snapshot", body: "", headers: headers, remote_ip: "10.0.0.5")
    ).to be(true)

    old_headers = sign_request_headers(
      server_id: "srv-123",
      api_secret: "old-secret",
      method: "GET",
      path: "/internal/status/snapshot"
    )
    expect(
      verifier.verify!(method: "GET", path: "/internal/status/snapshot", body: "", headers: old_headers, remote_ip: "10.0.0.5")
    ).to be(true)
  end

  it "rejects invalid signatures, expired timestamps, and disallowed IPs" do
    bad_headers = sign_request_headers(
      server_id: "srv-123",
      api_secret: "wrong-secret",
      method: "GET",
      path: "/internal/status/snapshot"
    )
    expect {
      verifier.verify!(method: "GET", path: "/internal/status/snapshot", body: "", headers: bad_headers, remote_ip: "10.0.0.5")
    }.to raise_error(WsmClient::AuthenticationError, /Invalid HMAC/)

    stale_headers = sign_request_headers(
      server_id: "srv-123",
      api_secret: "primary-secret",
      method: "GET",
      path: "/internal/status/snapshot",
      timestamp: Time.now.to_i - 300
    )
    expect {
      verifier.verify!(method: "GET", path: "/internal/status/snapshot", body: "", headers: stale_headers, remote_ip: "10.0.0.5")
    }.to raise_error(WsmClient::AuthenticationError, /outside allowed window/)

    good_headers = sign_request_headers(
      server_id: "srv-123",
      api_secret: "primary-secret",
      method: "GET",
      path: "/internal/status/snapshot"
    )
    expect {
      verifier.verify!(method: "GET", path: "/internal/status/snapshot", body: "", headers: good_headers, remote_ip: "203.0.113.99")
    }.to raise_error(WsmClient::AuthenticationError, /allowed_portal_ips/)
  end
end
