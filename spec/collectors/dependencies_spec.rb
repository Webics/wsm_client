# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Collectors::Dependencies do
  let(:sample_gemfile) do
    <<~RUBY
      source "https://rubygems.org"
      gem "rails", "~> 8.0.0"
      gem "delayed_job_active_record"

      group :development, :test do
        gem "rspec-rails"
      end
    RUBY
  end

  let(:sample_lockfile) do
    <<~LOCK
      GEM
        remote: https://rubygems.org/
        specs:
          activesupport (8.0.1)
          delayed_job (4.1.11)
          delayed_job_active_record (4.1.8)
            delayed_job (>= 4.0)
          rails (8.0.1)
            activesupport (= 8.0.1)
          rspec-rails (7.1.0)

      PLATFORMS
        ruby

      DEPENDENCIES
        delayed_job_active_record
        rails (~> 8.0.0)
        rspec-rails

      RUBY VERSION
         ruby 3.4.1p0

      BUNDLED WITH
         2.6.2
    LOCK
  end

  it "parses Gemfile.lock and Gemfile groups with a deterministic SHA-256 fingerprint" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile"), sample_gemfile)
      File.write(File.join(dir, "Gemfile.lock"), sample_lockfile)

      collector = described_class.new(app_root: dir)
      result = collector.collect

      expect(result[:lockfile_sha256]).to eq(collector.fingerprint)
      expect(result[:rails_version]).to eq("8.0.1")
      expect(result[:bundler_version]).to eq("2.6.2")

      rails = result[:gems].find { |g| g[:name] == "rails" }
      rspec = result[:gems].find { |g| g[:name] == "rspec-rails" }
      as = result[:gems].find { |g| g[:name] == "activesupport" }

      expect(rails).to include(version: "8.0.1", direct: true, groups: ["default"])
      expect(rspec).to include(version: "7.1.0", direct: true, groups: %w[development test])
      expect(as).to include(version: "8.0.1", direct: false)
    end
  end
end
