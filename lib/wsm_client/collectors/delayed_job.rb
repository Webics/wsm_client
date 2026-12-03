# frozen_string_literal: true

require "open3"
require "time"

module WsmClient
  module Collectors
    class DelayedJob
      MAX_FAILURE_SAMPLES = 5
      MAX_ERROR_CHARS = 240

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
          next if line.include?("wsm-client") || line.include?("wsm-agent") || line.include?("ps -eo")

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
              SUM(CASE WHEN failed_at IS NULL AND locked_at IS NOT NULL THEN 1 ELSE 0 END) AS locked_count,
              SUM(CASE WHEN failed_at IS NOT NULL THEN 1 ELSE 0 END) AS failed_count,
              MIN(CASE WHEN failed_at IS NULL AND locked_at IS NULL AND run_at <= CURRENT_TIMESTAMP THEN run_at END) AS oldest_ready_at
            FROM delayed_jobs
          SQL

          oldest_age_sec = compute_age_seconds(counts["oldest_ready_at"])

          queue_rows = conn.select_all(squish(<<~SQL))
            SELECT
              COALESCE(queue, 'default') AS queue_name,
              SUM(CASE WHEN failed_at IS NULL THEN 1 ELSE 0 END) AS active_count,
              SUM(CASE WHEN failed_at IS NOT NULL THEN 1 ELSE 0 END) AS failed_count
            FROM delayed_jobs
            GROUP BY COALESCE(queue, 'default')
          SQL

          queues = queue_rows.each_with_object({}) do |row, acc|
            acc[row["queue_name"]] = {
              active: row["active_count"].to_i,
              failed: row["failed_count"].to_i
            }
          end

          failure_rows = conn.select_all(squish(<<~SQL))
            SELECT id, queue, attempts, failed_at, last_error
            FROM delayed_jobs
            WHERE failed_at IS NOT NULL
            ORDER BY failed_at DESC
            LIMIT #{MAX_FAILURE_SAMPLES}
          SQL

          recent_failures = failure_rows.map do |row|
            {
              id: row["id"],
              queue: row["queue"] || "default",
              attempts: row["attempts"].to_i,
              failed_at: format_time(row["failed_at"]),
              error_summary: sanitize_error_summary(row["last_error"])
            }
          end

          {
            status: "ok",
            total_count: counts["total_count"].to_i,
            pending_count: counts["pending_count"].to_i,
            locked_count: counts["locked_count"].to_i,
            failed_count: counts["failed_count"].to_i,
            oldest_pending_age_sec: oldest_age_sec,
            queues: queues,
            recent_failures: recent_failures
          }
        end
      rescue StandardError => e
        {
          status: "error",
          error: "#{e.class}: #{e.message}"[0, 300]
        }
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

        first_line = raw_error.to_s.lines.first.to_s.strip
        # Redact obvious tokens/emails/passwords before sending over the wire
        redacted = first_line
          .gsub(/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/, "[REDACTED_EMAIL]")
          .gsub(/(password|secret|token|api_key|authorization)\s*[:=]\s*\S+/i, '\1=[REDACTED]')
        redacted[0, MAX_ERROR_CHARS]
      end

      def squish(sql)
        sql.gsub(/\s+/, " ").strip
      end
    end
  end
end
