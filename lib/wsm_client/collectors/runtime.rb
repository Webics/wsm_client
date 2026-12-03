# frozen_string_literal: true

require "open3"

module WsmClient
  module Collectors
    class Runtime
      def initialize(app_root:, rails_env:)
        @app_root = app_root
        @rails_env = rails_env
      end

      def collect
        {
          ruby_version: RUBY_VERSION,
          ruby_description: RUBY_DESCRIPTION,
          rails_version: detect_rails_version,
          environment: @rails_env,
          revision: revision,
          pid: Process.pid
        }
      end

      private

      def detect_rails_version
        return ::Rails.version if defined?(::Rails) && ::Rails.respond_to?(:version)

        nil
      end

      # The deployed revision doesn't change while this process runs, so look it up once.
      def revision
        return @revision if defined?(@revision)

        @revision = detect_revision
      end

      def detect_revision
        env_rev = ENV["WSM_APP_REVISION"] || ENV["GIT_COMMIT"] || ENV["RENDER_GIT_COMMIT"]
        return env_rev.strip unless env_rev.nil? || env_rev.strip.empty?

        revision_file = File.join(@app_root, "REVISION")
        if File.file?(revision_file)
          content = File.read(revision_file).strip
          return content unless content.empty?
        end

        out, _err, status = Open3.capture3("git", "-C", @app_root, "rev-parse", "--short=12", "HEAD")
        status.success? ? out.strip : nil
      rescue StandardError
        nil
      end
    end
  end
end
