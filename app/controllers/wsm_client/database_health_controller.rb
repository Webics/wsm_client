# frozen_string_literal: true

module WsmClient
  # GET <mount_path>/database_health: table sizes, pending migrations, expensive queries
  # and the last backup. Heavier than /snapshot, so the portal asks for it every few minutes.
  class DatabaseHealthController < ApplicationController
    def show
      render json: WsmClient.database_health_collector.collect
    end
  end
end
