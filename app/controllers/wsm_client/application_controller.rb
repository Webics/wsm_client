# frozen_string_literal: true

module WsmClient
  class ApplicationController < ::ActionController::API
    before_action :authenticate_wsm!

    rescue_from WsmClient::ConfigurationError do |e|
      WsmClient.configuration.logger.error("WsmClient configuration error: #{e.message}")
      render json: { error: "WsmClient is not properly configured" }, status: :service_unavailable
    end

    private

    def authenticate_wsm!
      WsmClient.request_verifier.verify!(
        method: request.request_method,
        path: request.path,
        body: request.raw_post,
        headers: {
          "x-wsm-server-id" => request.headers["X-WSM-Server-Id"],
          "x-wsm-timestamp" => request.headers["X-WSM-Timestamp"],
          "x-wsm-nonce" => request.headers["X-WSM-Nonce"],
          "x-wsm-signature" => request.headers["X-WSM-Signature"]
        },
        remote_ip: request.remote_ip
      )
    rescue WsmClient::AuthenticationError => e
      render json: { error: e.message }, status: :unauthorized
    end
  end
end
