# frozen_string_literal: true

module WsmClient
  class SnapshotsController < ApplicationController
    def show
      include_deps = params[:include_dependencies].to_s == "true"
      snapshot = WsmClient.snapshot_collector.collect(include_dependencies: include_deps)

      render json: snapshot
    end
  end
end
