# frozen_string_literal: true

WsmClient::Engine.routes.draw do
  get "snapshot", to: "snapshots#show"
  post "commands", to: "commands#create"
  get "database_health", to: "database_health#show"
end
