# frozen_string_literal: true

require "json"

module WsmClient
  class CommandsController < ApplicationController
    def create
      raw_body = request.raw_post.to_s
      payload = raw_body.empty? ? {} : JSON.parse(raw_body)
      result = WsmClient.command_dispatcher.dispatch(payload)

      http_status = result.status == "rejected" ? :forbidden : :ok
      render json: result.to_h, status: http_status
    rescue JSON::ParserError
      render json: { error: "Invalid JSON command payload" }, status: :bad_request
    end
  end
end
