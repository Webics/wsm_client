# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Crypto::ReplayCache do
  it "shares replay state across separate instances backed by the same file (multi-worker Puma)" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "replay_cache.json")
      worker_a = described_class.new(path: path, ttl: 120)
      worker_b = described_class.new(path: path, ttl: 120)

      expect(worker_a.record_if_new("nonce-1", now: 1_000)).to be(true)
      expect(worker_b.seen?("nonce-1", now: 1_010)).to be(true)
      expect(worker_b.record_if_new("nonce-1", now: 1_010)).to be(false)

      # After TTL expires, entry is pruned and allowed again
      expect(worker_b.record_if_new("nonce-1", now: 1_200)).to be(true)
    end
  end
end
