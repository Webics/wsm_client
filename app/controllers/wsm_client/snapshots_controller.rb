# frozen_string_literal: true

module WsmClient
  class SnapshotsController < ApplicationController
    def show
      render json: WsmClient.snapshot_collector.collect(include_dependencies: params[:include_dependencies] == "true")
    end
  end
end
