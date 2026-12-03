# frozen_string_literal: true

require "rails/generators/base"

module WsmClient
  module Generators
    class InstallGenerator < ::Rails::Generators::Base
      source_root File.expand_path("templates", __dir__)
      desc "Mounts WsmClient::Engine at the given endpoint path and creates config/initializers/wsm_client.rb."

      argument :mount_path,
               type: :string,
               desc: "Route path where WsmClient::Engine will be mounted (e.g. /internal/status)"

      def validate_mount_path
        normalized = normalized_mount_path
        return if normalized.length > 1

        raise ::Thor::Error,
              "A non-root mount_path is required (e.g. `rails generate wsm_client:install /internal/wsm`)."
      end

      def copy_initializer
        template "wsm_client.rb.tt", "config/initializers/wsm_client.rb"
      end

      def mount_engine
        route %(mount WsmClient::Engine => "#{normalized_mount_path}")
      end

      private

      def normalized_mount_path
        path = mount_path.to_s.strip
        path = "/#{path}" unless path.start_with?("/")
        path.sub(%r{/+\z}, "")
      end
    end
  end
end
