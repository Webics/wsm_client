# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::RequestStats::Subscriber do
  def instrument(payload, &block)
    ActiveSupport::Notifications.instrument("process_action.action_controller", payload, &(block || proc {}))
  end

  let(:base) { { controller: "OrdersController", action: "show", method: "GET", db_runtime: 1.5, view_runtime: 2.5 } }

  def report
    WsmClient.request_stats.report
  end

  it "is installed by the engine" do
    expect(described_class).to be_installed
  end

  it "records controller actions and their unhandled exceptions" do
    instrument(base.merge(status: 200))
    expect { instrument(base) { raise ArgumentError, "bad input" } }.to raise_error(ArgumentError)

    hour = report[:hours].last
    expect(hour[:endpoints].first).to include(name: "OrdersController#show", count: 2, errors: 1)
    expect(hour[:exceptions].map { |x| [x[:class], x[:endpoint], x[:source]] }).to eq([%w[ArgumentError OrdersController#show request]])
  end

  it "does not count exceptions Rails answers with a 4xx" do
    expect { instrument(base) { raise ActionController::RoutingError, "nope" } }.to raise_error(ActionController::RoutingError)

    hour = report[:hours].last
    expect(hour[:endpoints].first).to include(count: 1, errors: 0)
    expect(hour[:exceptions]).to be_empty
  end

  it "skips the engine's own requests" do
    instrument(base.merge(controller: "WsmClient::SnapshotsController", status: 200))
    expect(report[:hours]).to be_empty
  end

  it "records unhandled errors from the Rails error reporter once" do
    error = RuntimeError.new("job exploded")
    Rails.error.report(error, handled: false, source: "application.active_job")
    Rails.error.report(error, handled: false, source: "application.active_job")
    Rails.error.report(RuntimeError.new("handled"), handled: true)

    exceptions = report[:hours].last[:exceptions]
    expect(exceptions.map { |x| [x[:message], x[:source], x[:count]] }).to eq([["job exploded", "job", 1]])
  end

  it "does not double count an action's exception reported again by the executor" do
    error = nil
    expect do
      instrument(base) { raise(error = StandardError.new("once")) }
    end.to raise_error(StandardError)
    Rails.error.report(error, handled: false, source: "application.action_dispatch")

    expect(report[:hours].last[:exceptions].sum { |x| x[:count] }).to eq(1)
  end

  it "records nothing when tracking is switched off" do
    WsmClient.configuration.track_requests = false
    instrument(base.merge(status: 500))
    Rails.error.report(RuntimeError.new("x"), handled: false)

    expect(report[:hours]).to be_empty
    expect(WsmClient::Collectors::Requests.new(config: WsmClient.configuration).collect).to eq(enabled: false)
  end

  it "flags slow requests with the configured threshold" do
    WsmClient.configuration.slow_request_ms = 0
    instrument(base.merge(status: 200))
    expect(report[:minutes].last[:slow]).to eq(1)
  end
end
