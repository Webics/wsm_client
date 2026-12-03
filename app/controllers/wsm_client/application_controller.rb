# frozen_string_literal: true

module WsmClient
  class ApplicationController < ::ActionController::API
    before_action :authenticate!

    private

    # Any authentication failure looks exactly like a route that doesn't exist, so scanners
    # learn nothing. The reason is only written to the app's own log.
    def authenticate!
      WsmClient.request_verifier.verify!(
        method: request.request_method,
        path: request.path,
        body: request.raw_post,
        headers: request.headers,
        remote_ip: request.remote_ip
      )
    rescue WsmClient::AuthenticationError => e
      logger&.warn("[wsm_client] rejected request from #{request.remote_ip}: #{e.message}")
      head :not_found
    end
  end
end
