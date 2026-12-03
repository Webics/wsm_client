# frozen_string_literal: true

require "time"

module WsmClient
  module Collectors
    # Deeper database inspection served at GET <mount_path>/database_health: table sizes,
    # pending migrations, the most expensive queries and a "did a backup run recently" signal.
    #
    # It runs more queries than the snapshot's `SELECT 1`, so the portal asks for it every
    # few minutes instead of on every poll. Every section is independent: one that fails or
    # isn't supported by the adapter comes back as `{ available: false, reason: ... }` and the
    # rest still works. PostgreSQL gets a per-section statement timeout.
    class DatabaseHealth
      TABLE_LIMIT = 25
      QUERY_LIMIT = 10
      PENDING_MIGRATIONS_LIMIT = 20
      STATEMENT_TIMEOUT_MS = 5_000
      LONG_RUNNING_SECONDS = 60
      QUERY_TEXT_LIMIT = 500

      # backup_path:  glob of backup files, relative to app_root or absolute ("/var/backups/app/*.sql.gz")
      # backup_check: callable returning the time of the last backup (Time/String), a Hash
      #               ({ last_backup_at:, size_bytes:, message: }) or nil when there is none.
      def initialize(app_root: Dir.pwd, backup_path: nil, backup_check: nil, pool: nil, now: -> { Time.now.utc })
        @app_root = app_root
        @pool = pool
        @backup_path = backup_path.to_s.strip
        @backup_check = backup_check
        @now = now
      end

      def collect
        return { status: "not_loaded" } unless pool

        pool.with_connection do |conn|
          kind = adapter_kind(conn)
          {
            status: "ok",
            collected_at: @now.call.iso8601,
            adapter: conn.adapter_name,
            server_version: section { server_version(conn, kind) },
            database_name: section { conn.respond_to?(:current_database) ? conn.current_database : nil },
            size_bytes: section { database_size(conn, kind) },
            tables: section { tables(conn, kind) },
            migrations: section { migrations(conn) },
            queries: section { queries(conn, kind) },
            connections: section { connections(conn, kind) },
            cache_hit_ratio: section { cache_hit_ratio(conn, kind) },
            backup: section { backup(conn, kind) }
          }
        end
      rescue StandardError => e
        { status: "error", collected_at: @now.call.iso8601, error: "#{e.class}: #{e.message}"[0, 300] }
      end

      private

      def pool
        @pool || (::ActiveRecord::Base.connection_pool if defined?(::ActiveRecord::Base))
      end

      def adapter_kind(conn)
        name = conn.adapter_name.to_s.downcase
        return :postgres if name.include?("postg")
        return :mysql if name.include?("mysql") || name.include?("trilogy") || name.include?("maria")
        return :sqlite if name.include?("sqlite")

        :other
      end

      # Wraps a section so a failure (or an unsupported adapter) never breaks the whole payload.
      def section
        yield
      rescue StandardError => e
        { available: false, reason: "#{e.class}: #{e.message}"[0, 300] }
      end

      def unsupported(kind)
        { available: false, reason: "Not supported for #{kind}" }
      end

      # PostgreSQL: run in a (sub)transaction with a local statement timeout, so a slow catalog
      # query can't hang the request, and an error can't leave the app's connection aborted.
      def guarded(conn, kind, &block)
        return yield unless kind == :postgres

        conn.transaction(requires_new: true) do
          conn.execute("SET LOCAL statement_timeout = #{STATEMENT_TIMEOUT_MS}")
          block.call
        end
      end

      # MySQL 5.7.8+ honours this hint on SELECTs; MariaDB treats it as a comment.
      def mysql_hint
        "/*+ MAX_EXECUTION_TIME(#{STATEMENT_TIMEOUT_MS}) */"
      end

      # --- Basics --------------------------------------------------------------

      def server_version(conn, kind)
        case kind
        when :postgres then conn.select_value("SHOW server_version")
        when :mysql then conn.select_value("SELECT VERSION()")
        when :sqlite then conn.select_value("SELECT sqlite_version()")
        end
      end

      def database_size(conn, kind)
        guarded(conn, kind) do
          case kind
          when :postgres
            int(conn.select_value("SELECT pg_database_size(current_database())"))
          when :mysql
            int(conn.select_value(
                  "SELECT #{mysql_hint} SUM(data_length + index_length) FROM information_schema.tables WHERE table_schema = DATABASE()"
                ))
          when :sqlite
            int(conn.select_value("PRAGMA page_count")) * int(conn.select_value("PRAGMA page_size"))
          end
        end
      end

      # --- Table sizes ---------------------------------------------------------

      def tables(conn, kind)
        guarded(conn, kind) do
          case kind
          when :postgres then postgres_tables(conn)
          when :mysql then mysql_tables(conn)
          when :sqlite then sqlite_tables(conn)
          else unsupported(kind)
          end
        end
      end

      def postgres_tables(conn)
        filter = <<~SQL
          c.relkind IN ('r', 'p', 'm')
          AND n.nspname NOT IN ('pg_catalog', 'information_schema')
          AND n.nspname NOT LIKE 'pg_toast%'
          AND n.nspname NOT LIKE 'pg_temp%'
        SQL
        rows = conn.select_all(<<~SQL).to_a
          SELECT n.nspname AS schema_name, c.relname AS name,
                 pg_total_relation_size(c.oid) AS total_bytes,
                 pg_relation_size(c.oid) AS data_bytes,
                 pg_indexes_size(c.oid) AS index_bytes,
                 GREATEST(c.reltuples, 0)::bigint AS estimated_rows,
                 s.n_dead_tup AS dead_rows,
                 GREATEST(s.last_vacuum, s.last_autovacuum) AS last_vacuum_at,
                 GREATEST(s.last_analyze, s.last_autoanalyze) AS last_analyze_at,
                 s.seq_scan AS seq_scans,
                 s.idx_scan AS index_scans
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
          LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
          WHERE #{filter}
          ORDER BY pg_total_relation_size(c.oid) DESC
          LIMIT #{TABLE_LIMIT}
        SQL
        total = conn.select_value("SELECT COUNT(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE #{filter}")

        {
          available: true,
          count: int(total),
          largest: rows.map do |r|
            {
              name: r["schema_name"] == "public" ? r["name"] : "#{r['schema_name']}.#{r['name']}",
              total_bytes: int(r["total_bytes"]),
              data_bytes: int(r["data_bytes"]),
              index_bytes: int(r["index_bytes"]),
              estimated_rows: int(r["estimated_rows"]),
              dead_rows: int_or_nil(r["dead_rows"]),
              last_vacuum_at: time(r["last_vacuum_at"]),
              last_analyze_at: time(r["last_analyze_at"]),
              seq_scans: int_or_nil(r["seq_scans"]),
              index_scans: int_or_nil(r["index_scans"])
            }
          end
        }
      end

      def mysql_tables(conn)
        rows = conn.select_all(<<~SQL).to_a
          SELECT #{mysql_hint} table_name AS name, table_rows AS estimated_rows,
                 data_length AS data_bytes, index_length AS index_bytes, data_free AS free_bytes
          FROM information_schema.tables
          WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'
          ORDER BY (data_length + index_length) DESC
          LIMIT #{TABLE_LIMIT}
        SQL
        total = conn.select_value(
          "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'"
        )

        {
          available: true,
          count: int(total),
          largest: rows.map do |r|
            r = r.transform_keys(&:downcase)
            {
              name: r["name"],
              total_bytes: int(r["data_bytes"]) + int(r["index_bytes"]),
              data_bytes: int(r["data_bytes"]),
              index_bytes: int(r["index_bytes"]),
              estimated_rows: int(r["estimated_rows"]),
              free_bytes: int(r["free_bytes"])
            }
          end
        }
      end

      # Per-table sizes need SQLite's dbstat virtual table, which not every build includes.
      def sqlite_tables(conn)
        names = conn.select_values("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        sizes = begin
          conn.select_all("SELECT name, SUM(pgsize) AS bytes FROM dbstat GROUP BY name").to_a.to_h { |r| [r["name"], int(r["bytes"])] }
        rescue StandardError
          nil
        end

        largest = names.map { |n| { name: n, total_bytes: sizes&.fetch(n, 0) } }
        largest = largest.sort_by { |t| -t[:total_bytes].to_i } if sizes
        result = { available: true, count: names.size, largest: largest.first(TABLE_LIMIT) }
        result[:note] = "Table sizes need SQLite's dbstat extension" unless sizes
        result
      end

      # --- Migrations ----------------------------------------------------------

      def migrations(conn)
        context = migration_context(conn)
        return { available: false, reason: "No migration context available" } unless context

        applied = context.get_all_versions.map(&:to_i)
        files = context.migrations
        pending = files.reject { |m| applied.include?(m.version.to_i) }

        {
          available: true,
          current_version: applied.max&.to_s,
          applied_count: applied.size,
          files_count: files.size,
          pending_count: pending.size,
          pending: pending.first(PENDING_MIGRATIONS_LIMIT).map { |m| { version: m.version.to_s, name: m.name.to_s } }
        }
      end

      def migration_context(conn)
        return pool.migration_context if pool.respond_to?(:migration_context)

        conn.migration_context if conn.respond_to?(:migration_context)
      end

      # --- Expensive queries ---------------------------------------------------

      def queries(conn, kind)
        case kind
        when :postgres then postgres_queries(conn)
        when :mysql then mysql_queries(conn)
        else unsupported(kind)
        end
      end

      def postgres_queries(conn)
        installed = guarded(conn, :postgres) { conn.select_value("SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements'") }
        unless installed
          return {
            available: false,
            reason: "pg_stat_statements is not installed",
            hint: "Add pg_stat_statements to shared_preload_libraries, restart PostgreSQL, then run CREATE EXTENSION pg_stat_statements;"
          }
        end

        modern = int(conn.select_value("SHOW server_version_num")) >= 130_000
        total_col = modern ? "total_exec_time" : "total_time"
        mean_col = modern ? "mean_exec_time" : "mean_time"
        max_col = modern ? "max_exec_time" : "max_time"

        rows = guarded(conn, :postgres) do
          conn.select_all(<<~SQL).to_a
            SELECT queryid::text AS id, query, calls, rows,
                   #{total_col} AS total_ms, #{mean_col} AS mean_ms, #{max_col} AS max_ms
            FROM pg_stat_statements
            WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
              AND query NOT ILIKE '%pg_stat_statements%'
            ORDER BY #{total_col} DESC
            LIMIT #{QUERY_LIMIT}
          SQL
        end
        stats_reset = section { guarded(conn, :postgres) { time(conn.select_value("SELECT stats_reset FROM pg_stat_statements_info")) } }

        {
          available: true,
          source: "pg_stat_statements",
          order: "total_time",
          stats_reset_at: stats_reset.is_a?(Hash) ? nil : stats_reset,
          top: rows.map { |r| query_row(r["id"], r["query"], r["calls"], r["rows"], r["total_ms"], r["mean_ms"], r["max_ms"]) }
        }
      end

      def mysql_queries(conn)
        rows = conn.select_all(<<~SQL).to_a
          SELECT #{mysql_hint} digest AS id, digest_text AS query, count_star AS calls, sum_rows_sent AS row_count,
                 sum_timer_wait / 1000000000 AS total_ms, avg_timer_wait / 1000000000 AS mean_ms,
                 max_timer_wait / 1000000000 AS max_ms
          FROM performance_schema.events_statements_summary_by_digest
          WHERE schema_name = DATABASE() AND digest_text IS NOT NULL
          ORDER BY sum_timer_wait DESC
          LIMIT #{QUERY_LIMIT}
        SQL

        if rows.empty?
          return {
            available: false,
            reason: "performance_schema has no statement digests for this database",
            hint: "Enable performance_schema (on by default in MySQL 5.7+, off in MariaDB)."
          }
        end

        {
          available: true,
          source: "performance_schema",
          order: "total_time",
          top: rows.map do |r|
            r = r.transform_keys(&:downcase)
            query_row(r["id"], r["query"], r["calls"], r["row_count"], r["total_ms"], r["mean_ms"], r["max_ms"])
          end
        }
      end

      def query_row(id, query, calls, rows, total_ms, mean_ms, max_ms)
        {
          id: id.to_s,
          query: clean_sql(query),
          calls: int(calls),
          rows: int(rows),
          total_ms: float(total_ms),
          mean_ms: float(mean_ms),
          max_ms: float(max_ms)
        }
      end

      # pg_stat_statements and performance_schema already replace literals with placeholders,
      # except in some utility statements; blank any string literal that is left, just in case.
      def clean_sql(text)
        text.to_s.gsub(/'(?:[^']|'')*'/, "'?'").gsub(/\s+/, " ").strip[0, QUERY_TEXT_LIMIT]
      end

      # --- Connections ---------------------------------------------------------

      def connections(conn, kind)
        guarded(conn, kind) do
          case kind
          when :postgres
            row = conn.select_all(<<~SQL).to_a.first || {}
              SELECT COUNT(*) AS used,
                     COUNT(*) FILTER (WHERE datname = current_database()) AS used_by_database,
                     COUNT(*) FILTER (WHERE state = 'active' AND datname = current_database() AND pid <> pg_backend_pid()
                                       AND now() - query_start > interval '#{LONG_RUNNING_SECONDS} seconds') AS long_running,
                     COUNT(*) FILTER (WHERE state LIKE 'idle in transaction%' AND datname = current_database()
                                       AND now() - state_change > interval '#{LONG_RUNNING_SECONDS} seconds') AS idle_in_transaction,
                     EXTRACT(EPOCH FROM MAX(now() - query_start) FILTER (WHERE state = 'active' AND datname = current_database()
                                       AND pid <> pg_backend_pid()))::bigint AS longest_query_seconds
              FROM pg_stat_activity
              WHERE backend_type = 'client backend'
            SQL
            {
              available: true,
              used: int(row["used"]),
              used_by_database: int(row["used_by_database"]),
              max: int(conn.select_value("SHOW max_connections")),
              long_running: int(row["long_running"]),
              idle_in_transaction: int(row["idle_in_transaction"]),
              longest_query_seconds: int_or_nil(row["longest_query_seconds"])
            }
          when :mysql
            used = conn.select_rows("SHOW GLOBAL STATUS LIKE 'Threads_connected'").first&.last
            long = conn.select_rows(<<~SQL).first || []
              SELECT #{mysql_hint} COUNT(*), MAX(time) FROM information_schema.processlist
              WHERE command NOT IN ('Sleep', 'Daemon', 'Binlog Dump') AND time > #{LONG_RUNNING_SECONDS}
            SQL
            {
              available: true,
              used: int(used),
              max: int(conn.select_value("SELECT @@max_connections")),
              long_running: int(long[0]),
              longest_query_seconds: int_or_nil(long[1])
            }
          else
            unsupported(kind)
          end
        end
      end

      def cache_hit_ratio(conn, kind)
        guarded(conn, kind) do
          case kind
          when :postgres
            ratio = conn.select_value(<<~SQL)
              SELECT SUM(heap_blks_hit)::float / NULLIF(SUM(heap_blks_hit) + SUM(heap_blks_read), 0)
              FROM pg_statio_user_tables
            SQL
            ratio.nil? ? nil : ratio.to_f.round(4)
          when :mysql
            status = conn.select_rows("SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_read%'").to_h
            requests = status["Innodb_buffer_pool_read_requests"].to_f
            requests.positive? ? (1 - (status["Innodb_buffer_pool_reads"].to_f / requests)).round(4) : nil
          end
        end
      end

      # --- Backups -------------------------------------------------------------
      #
      # The engine can't see backups that run elsewhere, so this reports the best signal it has:
      #   1. `database_backup_check` (a callable the app provides), else
      #   2. the newest file matching `database_backup_path`, else
      #   3. PostgreSQL WAL archiving (pg_stat_archiver), when archive_mode is on, else
      #   4. not_configured.
      # The portal decides whether the reported time is too old.

      def backup(conn, kind)
        return custom_backup if @backup_check
        return file_backup unless @backup_path.empty?

        wal = kind == :postgres ? wal_archiving(conn) : nil
        wal || {
          status: "not_configured",
          hint: "Set WSM_DB_BACKUP_PATH (a glob of your backup files) or config.database_backup_check"
        }
      end

      def custom_backup
        value = @backup_check.call
        case value
        when nil, false
          { status: "missing", source: "custom" }
        when Hash
          value = value.transform_keys(&:to_sym)
          at = time(value[:last_backup_at])
          {
            status: at ? "ok" : "missing",
            source: "custom",
            last_backup_at: at,
            size_bytes: int_or_nil(value[:size_bytes]),
            message: value[:message]&.to_s&.slice(0, 300)
          }.compact
        else
          at = time(value)
          at ? { status: "ok", source: "custom", last_backup_at: at } : { status: "missing", source: "custom" }
        end
      rescue StandardError => e
        { status: "error", source: "custom", message: "#{e.class}: #{e.message}"[0, 300] }
      end

      def file_backup
        pattern = File.expand_path(@backup_path, @app_root)
        files = Dir.glob(pattern).select { |f| File.file?(f) }.sort_by { |f| File.mtime(f) }
        if files.empty?
          return { status: "missing", source: "files", pattern: @backup_path, message: "No files match #{@backup_path}" }
        end

        newest = files.last
        previous = files[-2]
        {
          status: "ok",
          source: "files",
          pattern: @backup_path,
          file: File.basename(newest),
          last_backup_at: File.mtime(newest).utc.iso8601,
          size_bytes: File.size(newest),
          previous_size_bytes: previous && File.size(previous),
          files_count: files.size
        }.compact
      rescue StandardError => e
        { status: "error", source: "files", pattern: @backup_path, message: "#{e.class}: #{e.message}"[0, 300] }
      end

      def wal_archiving(conn)
        mode = conn.select_value("SHOW archive_mode").to_s
        return nil unless %w[on always].include?(mode)

        row = guarded(conn, :postgres) do
          conn.select_all("SELECT last_archived_time, failed_count, last_failed_time FROM pg_stat_archiver").to_a.first
        end
        return nil unless row

        at = time(row["last_archived_time"])
        {
          status: at ? "ok" : "missing",
          source: "wal_archiving",
          last_backup_at: at,
          failed_count: int(row["failed_count"]),
          last_failed_at: time(row["last_failed_time"])
        }.compact
      rescue StandardError
        nil
      end

      # --- Casting -------------------------------------------------------------

      def int(value)
        value.nil? ? 0 : value.to_i
      end

      def int_or_nil(value)
        value.nil? ? nil : value.to_i
      end

      def float(value)
        value.nil? ? 0.0 : value.to_f.round(2)
      end

      def time(value)
        return nil if value.nil? || value == ""

        t = value.respond_to?(:utc) ? value : Time.parse(value.to_s)
        t.utc.iso8601
      rescue ArgumentError
        nil
      end
    end
  end
end
