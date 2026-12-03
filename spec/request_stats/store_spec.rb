# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe WsmClient::RequestStats::Store do
  let(:now) { Time.utc(2026, 12, 3, 10, 15, 30) }
  let(:clock) { -> { now } }

  def boom(message = "boom", line: 12, app_root: "/app")
    raise NoMethodError, message
  rescue NoMethodError => e
    e.set_backtrace([
      "/usr/local/bundle/gems/activesupport-8.0.2/lib/active_support/x.rb:5:in 'call'",
      "#{app_root}/app/models/order.rb:#{line}:in 'Order#total'",
      "#{app_root}/app/controllers/orders_controller.rb:7:in 'OrdersController#show'"
    ])
    e
  end

  def record(store, ms, status: 200, name: "OrdersController#show", at: now)
    store.record_request(name: name, method: "GET", status: status, duration_ms: ms, slow_ms: 1000, db_ms: 2, view_ms: 3, at: at)
  end

  it "aggregates requests per minute and endpoint per hour" do
    store = described_class.new(clock: clock)
    record(store, 40)
    record(store, 1200)
    record(store, 300, status: 500)
    record(store, 80, name: "HomeController#index")

    report = store.report
    minute = report[:minutes].last
    expect(minute).to include(t: "2026-12-03T10:15:00Z", count: 4, errors: 1, slow: 1, max_ms: 1200.0)
    expect(minute[:histogram].sum).to eq(4)
    expect(report[:histogram_bounds_ms].size + 1).to eq(minute[:histogram].size)

    hour = report[:hours].last
    expect(hour[:t]).to eq("2026-12-03T10:00:00Z")
    orders = hour[:endpoints].first
    expect(orders).to include(name: "OrdersController#show", method: "GET", count: 3, errors: 1, slow: 1, db_ms: 6.0, view_ms: 9.0)
    expect(hour[:endpoints].map { |e| e[:name] }).to eq(%w[OrdersController#show HomeController#index])
    expect(report[:source_id]).to be_a(String)
  end

  it "groups exceptions by class and app location, ignoring line numbers" do
    store = described_class.new(clock: clock)
    store.record_exception(boom("undefined method 'x' for nil", line: 12), endpoint: "OrdersController#show", app_root: "/app")
    store.record_exception(boom("undefined method 'y' for nil", line: 14), endpoint: "OrdersController#show", app_root: "/app",
                                                                           at: now + 5)

    exceptions = store.report[:hours].last[:exceptions]
    expect(exceptions.size).to eq(1)
    expect(exceptions.first).to include(
      class: "NoMethodError", count: 2, location: "app/models/order.rb:14:in 'Order#total'",
      message: "undefined method 'y' for nil", source: "request", endpoint: "OrdersController#show",
      first_at: "2026-12-03T10:15:30Z", last_at: "2026-12-03T10:15:35Z"
    )
    expect(exceptions.first[:backtrace]).to eq(["app/models/order.rb:14:in 'Order#total'", "app/controllers/orders_controller.rb:7:in 'OrdersController#show'"])
    expect(exceptions.first[:fingerprint]).to match(/\A\h{16}\z/)
  end

  it "falls back to shortened gem paths when no app line is in the backtrace" do
    store = described_class.new(clock: clock)
    store.record_exception(boom, app_root: "/elsewhere")
    expect(store.report[:hours].last[:exceptions].first[:location]).to eq("activesupport-8.0.2/lib/active_support/x.rb:5:in 'call'")
  end

  it "shares numbers between processes through the file" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "tmp", "stats.json")
      worker_a = described_class.new(path: path, clock: clock)
      worker_b = described_class.new(path: path, clock: clock)
      record(worker_a, 100)
      record(worker_a, 100)
      worker_a.flush!
      record(worker_b, 200, status: 503)

      report = worker_b.report
      expect(report[:minutes].last).to include(count: 3, errors: 1)
      expect(worker_a.report[:source_id]).to eq(report[:source_id])
      expect(File.stat(path).mode & 0o777).to eq(0o600)
    end
  end

  it "does not wait for the lock while recording" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "stats.json")
      store = described_class.new(path: path, flush_interval: 0, clock: clock)
      File.open(path, File::RDWR | File::CREAT) do |held|
        held.flock(File::LOCK_EX)
        record(store, 10)
        expect(File.size(path)).to eq(0)
      end
      expect(store.report[:minutes].last[:count]).to eq(1)
    end
  end

  it "keeps per-process numbers with distinct source ids when there is no file" do
    a = described_class.new(clock: clock)
    b = described_class.new(clock: clock)
    record(a, 10)
    expect(a.report[:source_id]).not_to eq(b.report[:source_id])
    expect(b.report[:minutes]).to be_empty
  end

  it "recovers from a corrupt file" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "stats.json")
      File.write(path, "{nope")
      store = described_class.new(path: path, clock: clock)
      record(store, 10)
      expect(store.report[:minutes].last[:count]).to eq(1)
    end
  end

  it "drops buckets outside the retention window" do
    current = now
    store = described_class.new(clock: -> { current })
    record(store, 10, at: now)
    current = now + (4 * 3600)
    record(store, 10, at: current)

    report = store.report
    expect(report[:minutes].size).to eq(1)
    expect(report[:hours].map { |h| h[:t] }).to eq(["2026-12-03T14:00:00Z"])
  end

  it "caps the number of endpoints per hour" do
    stub_const("#{described_class}::MAX_ENDPOINTS_PER_HOUR", 2)
    store = described_class.new(clock: clock)
    %w[A#a B#b C#c D#d].each { |name| record(store, 10, name: name) }
    record(store, 10, name: "A#a")
    store.flush!
    %w[E#e A#a].each { |name| record(store, 10, name: name) }

    endpoints = store.report[:hours].last[:endpoints].to_h { |e| [e[:name], e[:count]] }
    expect(endpoints.keys).to contain_exactly("A#a", "B#b", "(other)")
    expect(endpoints["A#a"]).to eq(3)
    expect(endpoints["(other)"]).to eq(3)
  end
end
