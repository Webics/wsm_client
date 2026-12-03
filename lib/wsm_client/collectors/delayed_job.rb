# frozen_string_literal: true

require "open3"
require "time"

module WsmClient
  module Collectors
    class DelayedJob
      MAX_FAILURE_SAMPLES = 10
      MAX_ERROR_CHARS = 240
      MAX_DETAIL_LINES = 6
      MAX_DETAIL_CHARS = 1200
      MAX_CLASS_SCAN = 200
      MAX_FAILURE_CLASSES = 20
      ERROR_CHARS = 4000
      HANDLER_CHARS = 2000

      def initialize(app_root:, pid_dir: nil)
        @app_root = app_root
        @pid_dir = pid_dir
      end

      def collect
        workers = detect_workers
        queue_stats = collect_queue_stats

        {
          workers_count: workers[:pids].size,
          worker_pids: workers[:pids],
          worker_detection: workers[:source]
        }.merge(queue_stats)
      rescue StandardError => e
        {
          status: "error",
          error: "#{e.class}: #{e.message}"[0, 300],
          workers_count: 0,
          worker_pids: []
        }
      end

      private

      def detect_workers
        pid_file_pids = detect_pids_from_files
        return { pids: pid_file_pids, source: "pid_files" } unless pid_file_pids.empty?

        ps_pids = detect_pids_from_ps
        { pids: ps_pids, source: "ps" }
      end

      def detect_pids_from_files
        dir = @pid_dir || File.join(@app_root, "tmp", "pids")
        return [] unless Dir.exist?(dir)

        Dir.glob(File.join(dir, "delayed_job*.pid")).filter_map do |path|
          pid = File.read(path).strip.to_i
          next if pid <= 0

          process_alive?(pid) ? pid : nil
        rescue StandardError
          nil
        end.uniq.sort
      end

      def detect_pids_from_ps
        out, status = Open3.capture2("ps", "-eo", "pid=,args=")
        return [] unless status.success?

        out.lines.filter_map do |line|
          next unless line.include?("delayed_job")
          next if line.include?("ps -eo")

          pid = line.strip.split(/\s+/, 2).first.to_i
          pid > 0 ? pid : nil
        end.uniq.sort
      rescue StandardError
        []
      end

      def process_alive?(pid)
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def collect_queue_stats
        unless defined?(::ActiveRecord::Base)
          return { status: "db_not_loaded" }
        end

        ::ActiveRecord::Base.connection_pool.with_connection do |conn|
          unless conn.data_source_exists?("delayed_jobs")
            return { status: "not_installed" }
          end

          counts = conn.select_one(squish(<<~SQL))
            SELECT
              COUNT(*) AS total_count,
              SUM(CASE WHEN failed_at IS NULL AND locked_at IS NULL THEN 1 ELSE 0 END) AS pending_count,
              SUM(CASE WHEN failed_at IS NULL AND locked_at IS NULL AND run_at <= CURRENT_TIMESTAMP THEN 1 ELSE 0 END) AS ready_count,
              SUM(CASE WHEN failed_at IS NULL AND locked_at IS NOT NULL THEN 1 ELSE 0 END) AS locked_count,
              SUM(CASE WHEN failed_at IS NOT NULL THEN 1 ELSE 0 END) AS failed_count,
              MIN(CASE WHEN failed_at IS NULL AND locked_at IS NULL AND run_at <= CURRENT_TIMESTAMP THEN run_at END) AS oldest_ready_at,
              MIN(CASE WHEN failed_at IS NULL AND locked_at IS NOT NULL THEN locked_at END) AS oldest_locked_at
            FROM delayed_jobs
          SQL

          failed_count = counts["failed_count"].to_i
          failed = failed_count.zero? ? [] : failed_rows(conn, MAX_CLASS_SCAN)

          {
            status: "ok",
            total_count: counts["total_count"].to_i,
            pending_count: counts["pending_count"].to_i,
            ready_count: counts["ready_count"].to_i,
            locked_count: counts["locked_count"].to_i,
            failed_count: failed_count,
            oldest_pending_age_sec: compute_age_seconds(counts["oldest_ready_at"]),
            oldest_locked_age_sec: compute_age_seconds(counts["oldest_locked_at"]),
            oldest_pending: oldest_pending_job(conn),
            queues: queue_stats(conn),
            recent_failures: recent_failures(failed),
            failures_by_class: failures_by_class(failed),
            failures_sampled: failed.size
          }
        end
      rescue StandardError => e
        {
          status: "error",
          error: "#{e.class}: #{e.message}"[0, 300]
        }
      end

      def queue_stats(conn)
        rows = conn.select_all(squish(<<~SQL))
          SELECT
            COALESCE(queue, 'default') AS queue_name,
            SUM(CASE WHEN failed_at IS NULL THEN 1 ELSE 0 END) AS active_count,
            SUM(CASE WHEN failed_at IS NULL AND locked_at IS NULL AND run_at <= CURRENT_TIMESTAMP THEN 1 ELSE 0 END) AS ready_count,
            SUM(CASE WHEN failed_at IS NOT NULL THEN 1 ELSE 0 END) AS failed_count,
            MIN(CASE WHEN failed_at IS NULL AND locked_at IS NULL AND run_at <= CURRENT_TIMESTAMP THEN run_at END) AS oldest_ready_at
          FROM delayed_jobs
          GROUP BY COALESCE(queue, 'default')
        SQL

        rows.each_with_object({}) do |row, acc|
          acc[row["queue_name"]] = {
            active: row["active_count"].to_i,
            ready: row["ready_count"].to_i,
            failed: row["failed_count"].to_i,
            oldest_ready_age_sec: compute_age_seconds(row["oldest_ready_at"])
          }
        end
      end

      # The job that has waited longest for a worker (ready to run, not locked, not failed).
      def oldest_pending_job(conn)
        row = conn.select_one(squish(<<~SQL))
          SELECT id, queue, attempts, priority, run_at, created_at, SUBSTR(handler, 1, #{HANDLER_CHARS}) AS handler_head
          FROM delayed_jobs
          WHERE failed_at IS NULL AND locked_at IS NULL AND run_at <= CURRENT_TIMESTAMP
          ORDER BY run_at ASC
          LIMIT 1
        SQL
        return nil unless row

        {
          id: row["id"],
          job_class: JobHandler.job_class(row["handler_head"]),
          queue: row["queue"] || "default",
          attempts: row["attempts"].to_i,
          priority: row["priority"].to_i,
          run_at: format_time(row["run_at"]),
          created_at: format_time(row["created_at"]),
          waiting_sec: compute_age_seconds(row["run_at"])
        }
      end

      def recent_failures(rows)
        rows.first(MAX_FAILURE_SAMPLES).map do |row|
          {
            id: row["id"],
            job_class: JobHandler.job_class(row["handler_head"]),
            queue: row["queue"] || "default",
            attempts: row["attempts"].to_i,
            failed_at: format_time(row["failed_at"]),
            error_summary: sanitize_error_summary(row["error_head"]),
            error_detail: sanitize_error_detail(row["error_head"])
          }
        end
      end

      # Groups failed jobs by job class. Only the newest MAX_CLASS_SCAN failures are read,
      # so `failures_sampled` < `failed_count` means the counts cover that window.
      def failures_by_class(rows)
        groups = rows.group_by { |row| JobHandler.job_class(row["handler_head"]) }

        by_class = groups.map do |job_class, class_rows|
          last = class_rows.first # rows are newest first
          {
            job_class: job_class,
            count: class_rows.size,
            queues: class_rows.map { |r| r["queue"] || "default" }.uniq.sort,
            last_failed_at: format_time(last["failed_at"]),
            last_job_id: last["id"],
            last_attempts: last["attempts"].to_i,
            last_error: sanitize_error_summary(last["error_head"]),
            last_error_detail: sanitize_error_detail(last["error_head"])
          }
        end

        by_class.sort_by { |c| [-c[:count], c[:job_class]] }.first(MAX_FAILURE_CLASSES)
      end

      def failed_rows(conn, limit)
        conn.select_all(squish(<<~SQL)).to_a
          SELECT id, queue, attempts, failed_at,
                 SUBSTR(last_error, 1, #{ERROR_CHARS}) AS error_head,
                 SUBSTR(handler, 1, #{HANDLER_CHARS}) AS handler_head
          FROM delayed_jobs
          WHERE failed_at IS NOT NULL
          ORDER BY failed_at DESC, id DESC
          LIMIT #{limit.to_i}
        SQL
      end

      def compute_age_seconds(value)
        return 0 if value.nil?

        time = value.is_a?(Time) ? value : Time.parse(value.to_s)
        [(Time.now.utc - time.utc).to_i, 0].max
      rescue StandardError
        0
      end

      def format_time(value)
        return nil if value.nil?

        (value.is_a?(Time) ? value : Time.parse(value.to_s)).utc.iso8601
      rescue StandardError
        value.to_s
      end

      def sanitize_error_summary(raw_error)
        return nil if raw_error.nil?

        redact(raw_error.to_s.lines.first.to_s.strip)[0, MAX_ERROR_CHARS]
      end

      # The first few lines of the error (message plus the top of the backtrace), redacted.
      def sanitize_error_detail(raw_error)
        return nil if raw_error.nil?

        lines = raw_error.to_s.lines.map(&:rstrip).reject(&:empty?).first(MAX_DETAIL_LINES)
        lines.map { |line| redact(line) }.join("\n")[0, MAX_DETAIL_CHARS]
      end

      # Redact obvious credentials/emails before sending over the wire
      def redact(text)
        text
          .gsub(%r{(://)[^/\s:@]+:[^/\s@]+@}, '\1[REDACTED]@')
          .gsub(/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/, "[REDACTED_EMAIL]")
          .gsub(/(password|secret|token|api_key|authorization)(["']?\s*[:=]>?\s*)\S+/i, '\1=[REDACTED]')
      end

      def squish(sql)
        sql.gsub(/\s+/, " ").strip
      end
    end
  end
end
