# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Crypto::HmacSigner do
  subject(:signer) { described_class.new(server_id: "srv-123", api_secret: "super-secret-key") }

  it "produces deterministic HMAC-SHA256 headers matching the canonical request format" do
    body = '{"hello":"world"}'
    headers = signer.headers_for(
      method: "post",
      path: "/api/v1/heartbeat",
      body: body,
      timestamp: 1_700_000_000,
      nonce: "nonce-abc"
    )

    expect(headers["X-WSM-Server-Id"]).to eq("srv-123")
    expect(headers["X-WSM-Timestamp"]).to eq("1700000000")
    expect(headers["X-WSM-Nonce"]).to eq("nonce-abc")

    body_sha = OpenSSL::Digest::SHA256.hexdigest(body)
    expected_canonical = "POST\n/api/v1/heartbeat\n1700000000\nnonce-abc\n#{body_sha}"
    expected_sig = OpenSSL::HMAC.hexdigest("SHA256", "super-secret-key", expected_canonical)
    expect(headers["X-WSM-Signature"]).to eq(expected_sig)
  end
end
