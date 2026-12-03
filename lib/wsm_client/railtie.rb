# frozen_string_literal: true

module WsmClient
  class Railtie < ::Rails::Railtie
    initializer "wsm_client.defaults", before: :load_config_initializers do |app|
      WsmClient.configuration.load_from_rails!(app)
      WsmClient.reset_runtime_services!
    end
  end
end
