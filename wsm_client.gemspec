# frozen_string_literal: true

require_relative "lib/wsm_client/version"

Gem::Specification.new do |spec|
  spec.name = "wsm_client"
  spec.version = WsmClient::VERSION
  spec.authors = ["WSM"]
  spec.email = ["dev@example.com"]
  spec.homepage = "https://github.com/Webics/wsm_client"

  spec.summary = "Mountable Rails engine that lets a monitoring portal poll and operate a Rails app."
  spec.description = "Exposes an HMAC-authenticated endpoint, mounted at a path you choose, that a portal polls for host, Rails, database, " \
                     "Delayed Job and Gemfile.lock data, and runs Ed25519-signed, allowlisted commands " \
                     "such as restarting bin/delayed_job. No background processes."
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.files = Dir.chdir(__dir__) do
    Dir["{app,config,lib}/**/*", "README.md"].select { |f| File.file?(f) }
  end
  spec.require_paths = ["lib"]
  spec.metadata["source_code_uri"] = spec.homepage

  spec.add_dependency "actionpack", ">= 7.1"
  spec.add_dependency "railties", ">= 7.1"
  # Pure-Ruby stdlib gems required explicitly for Ruby 3.4+ / 4.0 compatibility
  spec.add_dependency "base64", ">= 0.2"
  spec.add_dependency "logger", ">= 1.6"

  spec.add_development_dependency "rake", "~> 13.0"
  spec.add_development_dependency "rspec", "~> 3.13"
end
