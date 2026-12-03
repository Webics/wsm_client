# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Crypto::ReplayCache do
  it "records a key once and forgets it after the TTL" do
    cache = described_class.new(ttl: 10)

    expect(cache.record_if_new("a", now: 100)).to be(true)
    expect(cache.record_if_new("a", now: 105)).to be(false)
    expect(cache.record_if_new("a", now: 111)).to be(true)
  end

  it "shares state between instances through the file (e.g. Puma workers)" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "tmp", "replay.json")
      expect(described_class.new(path: path).record_if_new("nonce-1")).to be(true)
      expect(described_class.new(path: path).record_if_new("nonce-1")).to be(false)
      expect(described_class.new(path: path).record_if_new("nonce-2")).to be(true)
    end
  end
end
