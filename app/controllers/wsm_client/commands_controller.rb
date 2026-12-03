# frozen_string_literal: true

require "json"

module WsmClient
  class CommandsController < ApplicationController
    def create
      result = WsmClient.command_dispatcher.dispatch(JSON.parse(request.raw_post.presence || "{}"))
      render json: result.to_h, status: result.status == "rejected" ? :forbidden : :ok
    rescue JSON::ParserError
      render json: { error: "Invalid JSON command payload" }, status: :bad_request
    end
  end
end
