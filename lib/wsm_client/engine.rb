# frozen_string_literal: true

module WsmClient
  class Engine < ::Rails::Engine
    isolate_namespace WsmClient

    initializer "wsm_client.defaults", before: :load_config_initializers do |app|
      WsmClient.configuration.apply_rails_defaults(app)
    end

    # Request timings and exceptions (opt out with WSM_TRACK_REQUESTS=false or config.track_requests = false).
    # (An initializer, so requiring the gem inside an already booted app doesn't run it.)
    initializer "wsm_client.request_stats" do |app|
      app.config.after_initialize do
        WsmClient::RequestStats::Subscriber.install! if WsmClient.configuration.track_requests?
      end
    end
  end
end
