# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe WsmClient::Collectors::DatabaseHealth do
  # Stands in for an ActiveRecord connection: answers SQL by the first matching pattern
  # and raises on anything unexpected, the way an adapter raises on an unsupported query.
  class FakeHealthConnection
    attr_reader :executed

    def initialize(adapter_name, answers)
      @adapter_name = adapter_name
      @answers = answers
      @executed = []
    end

    attr_reader :adapter_name

    def current_database = "app_production"
    def transaction(requires_new: false) = yield
    def execute(sql) = (@executed << sql)
    def select_value(sql) = answer(sql)
    def select_values(sql) = Array(answer(sql))
    def select_rows(sql) = answer(sql)
    def select_all(sql) = Array(answer(sql))

    private

    def answer(sql)
      match = @answers.find { |pattern, _| sql.match?(pattern) }
      raise "unexpected SQL: #{sql[0, 80]}" if match.nil?

      value = match.last
      raise value if value.is_a?(Exception)

      value.respond_to?(:call) ? value.call : value
    end
  end

  FakeMigration = Struct.new(:version, :name)

  class FakeMigrationContext
    def initialize(applied, files)
      @applied = applied
      @files = files
    end

    def get_all_versions = @applied # rubocop:disable Naming/AccessorMethodName
    def migrations = @files
  end

  class FakeHealthPool
    attr_reader :migration_context

    def initialize(conn, migration_context)
      @conn = conn
      @migration_context = migration_context
    end

    def with_connection = yield(@conn)
  end

  let(:migrations) do
    FakeMigrationContext.new(
      [20_260_101_000_001],
      [FakeMigration.new(20_260_101_000_001, "CreateWidgets"), FakeMigration.new(20_260_102_000_001, "AddColorToWidgets")]
    )
  end

  def collector(conn, **opts)
    described_class.new(pool: FakeHealthPool.new(conn, migrations), now: -> { Time.utc(2026, 12, 3, 12) }, **opts)
  end

  let(:postgres_answers) do
    {
      /SHOW server_version_num/ => "160004",
      /SHOW server_version/ => "16.4",
      /pg_database_size/ => "104857600",
      /pg_total_relation_size\(c.oid\) AS total_bytes/ => [
        { "schema_name" => "public", "name" => "orders", "total_bytes" => "73400320", "data_bytes" => "52428800",
          "index_bytes" => "20971520", "estimated_rows" => "120000", "dead_rows" => "1500",
          "last_vacuum_at" => "2026-12-02 03:00:00+00", "last_analyze_at" => nil, "seq_scans" => "4", "index_scans" => "9000" },
        { "schema_name" => "audit", "name" => "events", "total_bytes" => "1024", "data_bytes" => "1024",
          "index_bytes" => "0", "estimated_rows" => "3", "dead_rows" => nil,
          "last_vacuum_at" => nil, "last_analyze_at" => nil, "seq_scans" => nil, "index_scans" => nil }
      ],
      /SELECT COUNT\(\*\) FROM pg_class/ => "42",
      /FROM pg_extension WHERE extname = 'pg_stat_statements'/ => "1",
      /FROM pg_stat_statements_info/ => "2026-11-01 00:00:00+00",
      /FROM pg_stat_statements/ => [
        { "id" => "123", "query" => "SELECT * FROM orders WHERE email = 'leak@example.com' AND id = $1",
          "calls" => "5000", "rows" => "5000", "total_ms" => "12000.456", "mean_ms" => "2.4", "max_ms" => "300.1" }
      ],
      /FROM pg_stat_activity/ => [{ "used" => "12", "used_by_database" => "8", "long_running" => "1",
                                    "idle_in_transaction" => "0", "longest_query_seconds" => "95" }],
      /SHOW max_connections/ => "100",
      /pg_statio_user_tables/ => "0.99731",
      /SHOW archive_mode/ => "off"
    }
  end

  describe "PostgreSQL" do
    it "reports sizes, tables, migrations, expensive queries and connections" do
      data = collector(FakeHealthConnection.new("PostgreSQL", postgres_answers)).collect

      expect(data).to include(status: "ok", adapter: "PostgreSQL", server_version: "16.4",
                              database_name: "app_production", size_bytes: 104_857_600, cache_hit_ratio: 0.9973)
      expect(data[:tables][:count]).to eq(42)
      expect(data[:tables][:largest].first).to include(name: "orders", total_bytes: 73_400_320, estimated_rows: 120_000,
                                                       dead_rows: 1500, last_vacuum_at: "2026-12-02T03:00:00Z")
      expect(data[:tables][:largest].last[:name]).to eq("audit.events")
      expect(data[:migrations]).to include(pending_count: 1, applied_count: 1, files_count: 2, current_version: "20260101000001")
      expect(data[:migrations][:pending]).to eq([{ version: "20260102000001", name: "AddColorToWidgets" }])
      expect(data[:queries]).to include(available: true, source: "pg_stat_statements", stats_reset_at: "2026-11-01T00:00:00Z")
      expect(data[:queries][:top].first).to include(calls: 5000, total_ms: 12_000.46, mean_ms: 2.4)
      expect(data[:connections]).to include(used: 12, max: 100, long_running: 1, longest_query_seconds: 95)
      expect(data[:backup][:status]).to eq("not_configured")
    end

    it "blanks string literals left in query text" do
      data = collector(FakeHealthConnection.new("PostgreSQL", postgres_answers)).collect

      expect(data[:queries][:top].first[:query]).to eq("SELECT * FROM orders WHERE email = '?' AND id = $1")
    end

    it "sets a statement timeout for its own queries" do
      conn = FakeHealthConnection.new("PostgreSQL", postgres_answers)
      collector(conn).collect

      expect(conn.executed).to all(match(/SET LOCAL statement_timeout = 5000/))
      expect(conn.executed).not_to be_empty
    end

    it "explains how to enable slow query stats when pg_stat_statements is missing" do
      answers = postgres_answers.merge(/FROM pg_extension WHERE extname = 'pg_stat_statements'/ => nil)
      data = collector(FakeHealthConnection.new("PostgreSQL", answers)).collect

      expect(data[:queries]).to include(available: false, reason: "pg_stat_statements is not installed")
      expect(data[:queries][:hint]).to include("shared_preload_libraries")
      expect(data[:tables][:available]).to be(true)
    end

    it "keeps the other sections when one query fails" do
      answers = postgres_answers.merge(/pg_total_relation_size\(c.oid\) AS total_bytes/ => RuntimeError.new("permission denied for table x"))
      data = collector(FakeHealthConnection.new("PostgreSQL", answers)).collect

      expect(data[:tables]).to eq(available: false, reason: "RuntimeError: permission denied for table x")
      expect(data[:size_bytes]).to eq(104_857_600)
      expect(data[:migrations][:pending_count]).to eq(1)
    end

    it "uses WAL archiving as the backup signal when archive_mode is on" do
      answers = postgres_answers.merge(
        /SHOW archive_mode/ => "on",
        /FROM pg_stat_archiver/ => [{ "last_archived_time" => "2026-12-03 11:55:00+00", "failed_count" => "0", "last_failed_time" => nil }]
      )
      data = collector(FakeHealthConnection.new("PostgreSQL", answers)).collect

      expect(data[:backup]).to eq(status: "ok", source: "wal_archiving", last_backup_at: "2026-12-03T11:55:00Z", failed_count: 0)
    end
  end

  describe "MySQL" do
    let(:mysql_answers) do
      {
        /SELECT VERSION\(\)/ => "8.0.36",
        /SUM\(data_length \+ index_length\)/ => "2048",
        /table_name AS name/ => [{ "NAME" => "orders", "ESTIMATED_ROWS" => "10", "DATA_BYTES" => "1024",
                                   "INDEX_BYTES" => "512", "FREE_BYTES" => "0" }],
        /SELECT COUNT\(\*\) FROM information_schema.tables/ => "7",
        /events_statements_summary_by_digest/ => [{ "id" => "abc", "query" => "SELECT * FROM `orders` WHERE `id` = ?",
                                                    "calls" => "3", "row_count" => "3", "total_ms" => "9.5",
                                                    "mean_ms" => "3.1", "max_ms" => "5" }],
        /Threads_connected/ => [%w[Threads_connected 5]],
        /information_schema.processlist/ => [[0, nil]],
        /@@max_connections/ => "151",
        /Innodb_buffer_pool_read/ => [%w[Innodb_buffer_pool_read_requests 1000], %w[Innodb_buffer_pool_reads 10]]
      }
    end

    it "maps information_schema and performance_schema rows" do
      data = collector(FakeHealthConnection.new("Mysql2", mysql_answers)).collect

      expect(data[:size_bytes]).to eq(2048)
      expect(data[:tables][:largest]).to eq([{ name: "orders", total_bytes: 1536, data_bytes: 1024, index_bytes: 512,
                                               estimated_rows: 10, free_bytes: 0 }])
      expect(data[:queries][:source]).to eq("performance_schema")
      expect(data[:queries][:top].first).to include(calls: 3, mean_ms: 3.1)
      expect(data[:connections]).to include(used: 5, max: 151, long_running: 0)
      expect(data[:cache_hit_ratio]).to eq(0.99)
    end
  end

  describe "SQLite" do
    it "reports what SQLite can tell and marks the rest unsupported" do
      answers = {
        /sqlite_version/ => "3.45.1",
        /PRAGMA page_count/ => "10",
        /PRAGMA page_size/ => "4096",
        /FROM sqlite_master/ => %w[users posts],
        /FROM dbstat/ => RuntimeError.new("no such table: dbstat")
      }
      data = collector(FakeHealthConnection.new("SQLite", answers)).collect

      expect(data[:size_bytes]).to eq(40_960)
      expect(data[:tables]).to include(available: true, count: 2, note: "Table sizes need SQLite's dbstat extension")
      expect(data[:queries]).to eq(available: false, reason: "Not supported for sqlite")
      expect(data[:connections]).to eq(available: false, reason: "Not supported for sqlite")
      expect(data[:cache_hit_ratio]).to be_nil
    end
  end

  describe "backup signal" do
    let(:conn) { FakeHealthConnection.new("SQLite", { /./ => "1" }) }

    it "uses the newest file matching database_backup_path" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "backups"))
        old = File.join(root, "backups", "db-1.sql.gz")
        new = File.join(root, "backups", "db-2.sql.gz")
        File.write(old, "x" * 100)
        File.write(new, "x" * 40)
        File.utime(Time.utc(2026, 12, 1), Time.utc(2026, 12, 1), old)
        File.utime(Time.utc(2026, 12, 3, 2), Time.utc(2026, 12, 3, 2), new)

        backup = collector(conn, app_root: root, backup_path: "backups/*.sql.gz").collect[:backup]

        expect(backup).to eq(status: "ok", source: "files", pattern: "backups/*.sql.gz", file: "db-2.sql.gz",
                             last_backup_at: "2026-12-03T02:00:00Z", size_bytes: 40, previous_size_bytes: 100, files_count: 2)
      end
    end

    it "reports missing when no file matches" do
      Dir.mktmpdir do |root|
        backup = collector(conn, app_root: root, backup_path: "backups/*.dump").collect[:backup]
        expect(backup).to include(status: "missing", source: "files")
      end
    end

    it "accepts a callable returning a time or a hash" do
      backup = collector(conn, backup_check: -> { Time.utc(2026, 12, 3, 1) }).collect[:backup]
      expect(backup).to eq(status: "ok", source: "custom", last_backup_at: "2026-12-03T01:00:00Z")

      backup = collector(conn, backup_check: -> { { last_backup_at: "2026-12-02T23:00:00Z", size_bytes: 5, message: "s3" } }).collect[:backup]
      expect(backup).to eq(status: "ok", source: "custom", last_backup_at: "2026-12-02T23:00:00Z", size_bytes: 5, message: "s3")

      backup = collector(conn, backup_check: -> { raise "S3 unreachable" }).collect[:backup]
      expect(backup).to include(status: "error", message: "RuntimeError: S3 unreachable")
    end
  end

  it "reports not_loaded without ActiveRecord" do
    expect(described_class.new.collect).to eq(status: "not_loaded")
  end
end
