# frozen_string_literal: true

require_relative "lib/wsm_client/version"

Gem::Specification.new do |spec|
  spec.name = "wsm_client"
  spec.version = WsmClient::VERSION
  spec.authors = ["WSM"]
  spec.email = ["dev@example.com"]
  spec.homepage = "https://github.com/Webics/wsm_client"

  spec.summary = "Secure server monitoring, Gemfile inspection, and remote operations client for Rails."
  spec.description = "Lightweight client gem for WSM. " \
                     "Mounts as a Rails Engine (or standalone Rack/CLI client) to report host, Rails, database, " \
                     "Delayed Job, and Gemfile/Gemfile.lock telemetry and execute Ed25519-signed, allowlisted " \
                     "operational commands such as restarting bin/delayed_job."
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.metadata["source_code_uri"] = spec.homepage

  spec.files = Dir.chdir(__dir__) do
    Dir["{app,config,exe,lib}/**/*", "README.md"].select { |f| File.file?(f) }
  end
  spec.bindir = "exe"
  spec.executables = ["wsm-client"]
  spec.require_paths = ["lib"]

  # Pure-Ruby stdlib gems required explicitly for Ruby 3.4+ / 4.0 compatibility
  spec.add_dependency "base64", ">= 0.2"
  spec.add_dependency "logger", ">= 1.6"

  spec.add_development_dependency "rake", "~> 13.0"
  spec.add_development_dependency "rspec", "~> 3.13"
end
