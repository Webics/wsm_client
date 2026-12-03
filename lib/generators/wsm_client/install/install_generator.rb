# frozen_string_literal: true

require "rails/generators/base"
require "securerandom"

module WsmClient
  module Generators
    # Mounts the engine. All required settings live in credentials or ENV, so no initializer is generated.
    class InstallGenerator < ::Rails::Generators::Base
      desc "Mounts WsmClient::Engine at the path configured in credentials (wsm.mount_path) or WSM_MOUNT_PATH."

      # The path is read from config at boot, so it never appears in the app's source.
      def mount_engine
        route "mount WsmClient::Engine, at: WsmClient.mount_path if WsmClient.mount_path"
      end

      def show_credentials
        say <<~TEXT

          Add this to `bin/rails credentials:edit` (or set the matching WSM_* env vars).
          The engine is only mounted once mount_path is set.

            wsm:
              mount_path: "/#{SecureRandom.alphanumeric(24).downcase}"
              server_id: "<from your portal>"
              api_secret: "<from your portal>"
              public_key: "<from your portal>"
              allow_remote_commands: true

        TEXT
      end
    end
  end
end
