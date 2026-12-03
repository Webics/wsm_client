# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Collectors::System do
  it "collects basic host telemetry without raising" do
    data = described_class.new.collect

    expect(data[:hostname]).to be_a(String).and(satisfy { |s| !s.empty? })
    expect(data[:disk]).to be_a(Hash)
    expect(data[:disk][:used_percent]).to be_between(0, 100)
    expect(data[:memory]).to be_a(Hash)
    expect(data[:memory][:total_mb]).to be > 0
  end
end
