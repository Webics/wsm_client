# frozen_string_literal: true

require "spec_helper"

# delayed_job:retry_job / delayed_job:delete_job act on one failed job by id.
RSpec.describe WsmClient::Commands::DelayedJob do
  let(:connection) { double("connection") }
  let(:command) do
    config = WsmClient::Configuration.new
    config.app_root = Dir.pwd
    described_class.new(config: config)
  end

  before do
    conn = connection
    pool = Object.new
    pool.define_singleton_method(:with_connection) { |&blk| blk.call(conn) }
    base = Class.new do
      define_singleton_method(:connection_pool) { pool }
      define_singleton_method(:sanitize_sql_array) do |(sql, value)|
        sql.sub("?", value.to_s.match?(/\A\d+\z/) ? value.to_s : "'#{value}'")
      end
    end
    stub_const("ActiveRecord::Base", base)
  end

  it "re-queues a single failed job" do
    expect(connection).to receive(:update)
      .with(a_string_matching(/UPDATE delayed_jobs SET failed_at = NULL.*WHERE id = 42 AND failed_at IS NOT NULL\z/))
      .and_return(1)

    expect(command.call("delayed_job:retry_job", { "job_id" => 42 }))
      .to eq(exit_code: 0, output: "Re-queued failed delayed job 42.", timed_out: false)
  end

  it "deletes a single failed job" do
    expect(connection).to receive(:delete)
      .with("DELETE FROM delayed_jobs WHERE id = 42 AND failed_at IS NOT NULL").and_return(1)

    expect(command.call("delayed_job:delete_job", { "job_id" => "42" })[:output]).to eq("Deleted failed delayed job 42.")
  end

  it "accepts UUID job ids" do
    uuid = "0b6f1a4e-6b6c-4d4e-9b4e-3c2f3f5a6b7c"
    expect(connection).to receive(:delete).with(a_string_including("id = '#{uuid}'")).and_return(1)

    expect(command.call("delayed_job:delete_job", { "job_id" => uuid })[:exit_code]).to eq(0)
  end

  it "fails without changing anything when the job is gone or not failed" do
    allow(connection).to receive(:update).and_return(0)

    result = command.call("delayed_job:retry_job", { "job_id" => 9 })
    expect(result[:exit_code]).to eq(1)
    expect(result[:output]).to include("not found or not failed")
  end

  it "rejects missing or unsafe job ids before touching the database" do
    expect(connection).not_to receive(:update)
    expect(connection).not_to receive(:delete)

    [nil, "", "0", "-1", "1 OR 1=1", "1; DROP TABLE delayed_jobs", "abc", 1.5].each do |bad|
      expect { command.call("delayed_job:delete_job", { "job_id" => bad }) }
        .to raise_error(WsmClient::CommandRejectedError) { |e| expect(e.reason).to eq(:invalid_params) }
    end
  end
end
