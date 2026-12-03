# frozen_string_literal: true

module WsmClient
  class Engine < ::Rails::Engine
    isolate_namespace WsmClient

    initializer "wsm_client.defaults", before: :load_config_initializers do |app|
      WsmClient.configuration.load_from_rails!(app)
      WsmClient.reset_runtime_services!
    end
  end
end
