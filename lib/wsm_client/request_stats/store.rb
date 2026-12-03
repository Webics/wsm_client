# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"
require "time"

module WsmClient
  module RequestStats
    # Upper bounds (ms) of the duration histogram buckets. The last bucket counts everything slower.
    HISTOGRAM_BOUNDS_MS = [50, 100, 250, 500, 1000, 2500, 5000, 10_000].freeze

    # Aggregates request timings and exceptions into small time buckets:
    #
    #   minutes  totals per minute (requests, 5xx errors, slow requests, duration histogram), last 30 minutes
    #   hours    per Controller#action timings and grouped exceptions, current and 2 previous hours
    #
    # Every Puma worker (and delayed_job worker) on a host records into its own memory and, at most
    # every few seconds, merges that into one JSON file under tmp/ guarded by flock, so a snapshot
    # served by any process covers the whole host. Requests never wait for the lock: when it is busy
    # the data stays in memory until the next try. Without a writable file each process keeps its own
    # numbers and reports them under its own `source_id`; the portal sums sources.
    #
    # Nothing runs in the background: flushing happens inside the request that crosses the interval.
    class Store
      MINUTES_KEPT = 30
      HOURS_KEPT = 3
      MAX_ENDPOINTS_PER_HOUR = 200
      MAX_EXCEPTIONS_PER_HOUR = 100
      BACKTRACE_LINES = 8
      MESSAGE_LIMIT = 500
      FLUSH_INTERVAL = 5
      OTHER_ENDPOINT = "(other)"

      def initialize(path: nil, flush_interval: FLUSH_INTERVAL, clock: -> { Time.now })
        @path = path
        @flush_interval = flush_interval
        @clock = clock
        @mutex = Mutex.new
        reset_process_state!
      end

      # Records one finished controller action.
      def record_request(name:, method:, status:, duration_ms:, slow_ms:, db_ms: nil, view_ms: nil, at: @clock.call)
        error = status.to_i >= 500
        slow = duration_ms.to_f >= slow_ms.to_f
        minute = (at.to_i / 60) * 60
        hour = (at.to_i / 3600) * 3600

        synchronize do
          m = (@pending["minutes"][minute.to_s] ||= new_counter)
          add_timing(m, duration_ms, error, slow)

          endpoints = hour_bucket(@pending, hour)["endpoints"]
          key = "#{method} #{name}"
          e = (endpoints[key] ||= new_counter.merge("name" => name.to_s, "method" => method.to_s))
          add_timing(e, duration_ms, error, slow)
          e["db_ms"] = (e["db_ms"].to_f + db_ms.to_f).round(1)
          e["view_ms"] = (e["view_ms"].to_f + view_ms.to_f).round(1)
        end
        flush!(blocking: false) if flush_due?
      end

      # Records an exception, grouped by class and the first application backtrace line (without its
      # line number, so a group survives unrelated edits to the same file).
      def record_exception(exception, endpoint: nil, source: "request", app_root: nil, at: @clock.call)
        backtrace = Array(exception.backtrace)
        app_lines = app_root ? backtrace.select { |l| app_line?(l, app_root) }.map { |l| relative(l, app_root) } : []
        lines = app_lines.any? ? app_lines : backtrace.map { |l| shorten_gem_path(l) }
        location = lines.first.to_s
        klass = exception.class.name.to_s
        fingerprint = Digest::SHA256.hexdigest("#{klass}|#{location.sub(/:\d+(?=:in |\z)/, '')}")[0, 16]
        hour = (at.to_i / 3600) * 3600

        synchronize do
          entry = {
            "class" => klass,
            "message" => exception.message.to_s[0, MESSAGE_LIMIT],
            "location" => location,
            "backtrace" => lines.first(BACKTRACE_LINES),
            "endpoint" => endpoint,
            "source" => source.to_s,
            "count" => 1,
            "first_at" => at.to_i,
            "last_at" => at.to_i
          }
          merge_exception(hour_bucket(@pending, hour), fingerprint, entry)
        end
        flush!(blocking: false) if flush_due?
      end

      # Merges this process's pending numbers into the shared store and returns the store's content.
      # Returns nil when `blocking: false` and another process holds the lock.
      def flush!(blocking: true)
        synchronize do
          @last_flush = monotonic
          data = @path ? flush_to_file(blocking) : flush_to_memory
          return nil unless data

          @pending = empty_data
          data
        end
      end

      # The payload served in the snapshot's "requests" section.
      def report
        data = flush!(blocking: true)
        build_report(data)
      end

      private

      def synchronize(&block)
        reset_process_state! if @pid != Process.pid # forked: the parent's numbers are not ours
        @mutex.synchronize(&block)
      end

      def reset_process_state!
        @pid = Process.pid
        @mutex = Mutex.new
        @pending = empty_data
        @memory = empty_data.merge("id" => SecureRandom.uuid)
        @last_flush = monotonic
      end

      def flush_due?
        monotonic - @last_flush >= @flush_interval
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def flush_to_memory
        merge_data!(@memory, @pending)
        prune!(@memory)
        deep_copy(@memory)
      end

      def flush_to_file(blocking)
        FileUtils.mkdir_p(File.dirname(@path))
        File.open(@path, File::RDWR | File::CREAT, 0o600) do |file|
          locked = file.flock(blocking ? File::LOCK_EX : (File::LOCK_EX | File::LOCK_NB))
          return nil unless locked

          data = parse(file.read)
          data["id"] ||= SecureRandom.uuid
          merge_data!(data, @pending)
          prune!(data)
          file.rewind
          file.truncate(0)
          file.write(JSON.generate(data))
          file.flush
          data
        end
      rescue SystemCallError, IOError
        # Not writable (read-only tmp/, ...): keep numbers per process from now on.
        @path = nil
        flush_to_memory
      end

      def parse(raw)
        data = raw.to_s.empty? ? {} : JSON.parse(raw)
        return empty_data unless data.is_a?(Hash) && data["minutes"].is_a?(Hash) && data["hours"].is_a?(Hash)

        data
      rescue JSON::ParserError
        empty_data
      end

      def empty_data
        { "minutes" => {}, "hours" => {} }
      end

      def new_counter
        { "count" => 0, "errors" => 0, "slow" => 0, "total_ms" => 0.0, "max_ms" => 0.0,
          "hist" => Array.new(HISTOGRAM_BOUNDS_MS.size + 1, 0) }
      end

      def hour_bucket(data, hour)
        data["hours"][hour.to_s] ||= { "endpoints" => {}, "exceptions" => {}, "exceptions_dropped" => 0 }
      end

      def add_timing(counter, duration_ms, error, slow)
        ms = duration_ms.to_f
        counter["count"] += 1
        counter["errors"] += 1 if error
        counter["slow"] += 1 if slow
        counter["total_ms"] = (counter["total_ms"] + ms).round(1)
        counter["max_ms"] = [counter["max_ms"], ms.round(1)].max
        idx = HISTOGRAM_BOUNDS_MS.index { |bound| ms <= bound } || HISTOGRAM_BOUNDS_MS.size
        counter["hist"][idx] += 1
      end

      def merge_counter(dst, src)
        %w[count errors slow].each { |k| dst[k] = dst[k].to_i + src[k].to_i }
        %w[total_ms db_ms view_ms].each { |k| dst[k] = (dst[k].to_f + src[k].to_f).round(1) if src.key?(k) || dst.key?(k) }
        dst["max_ms"] = [dst["max_ms"].to_f, src["max_ms"].to_f].max
        dst["hist"] = Array(dst["hist"]).zip(Array(src["hist"])).map { |a, b| a.to_i + b.to_i } if src["hist"]
        dst
      end

      def merge_exception(hour_data, fingerprint, src)
        exceptions = hour_data["exceptions"]
        dst = exceptions[fingerprint]
        unless dst
          if exceptions.size >= MAX_EXCEPTIONS_PER_HOUR
            hour_data["exceptions_dropped"] = hour_data["exceptions_dropped"].to_i + src["count"].to_i
          else
            exceptions[fingerprint] = src.dup
          end
          return
        end

        newer = src["last_at"].to_i >= dst["last_at"].to_i
        dst["count"] = dst["count"].to_i + src["count"].to_i
        dst["first_at"] = [dst["first_at"].to_i, src["first_at"].to_i].min
        dst["last_at"] = [dst["last_at"].to_i, src["last_at"].to_i].max
        %w[message location backtrace endpoint source].each { |k| dst[k] = src[k] if newer && src[k] }
      end

      def merge_data!(dst, src)
        src["minutes"].each do |minute, counter|
          merge_counter(dst["minutes"][minute] ||= new_counter, counter)
        end

        src["hours"].each do |hour, bucket|
          target = hour_bucket(dst, hour)
          bucket["endpoints"].each do |key, counter|
            if (existing = target["endpoints"][key])
              merge_counter(existing, counter)
            elsif target["endpoints"].size < MAX_ENDPOINTS_PER_HOUR
              target["endpoints"][key] = counter.merge("hist" => counter["hist"].dup)
            else
              other = (target["endpoints"][OTHER_ENDPOINT] ||= new_counter.merge("name" => OTHER_ENDPOINT, "method" => ""))
              merge_counter(other, counter)
            end
          end
          bucket["exceptions"].each { |fp, entry| merge_exception(target, fp, entry) }
          target["exceptions_dropped"] = target["exceptions_dropped"].to_i + bucket["exceptions_dropped"].to_i
        end
        dst
      end

      def prune!(data)
        now = @clock.call.to_i
        oldest_minute = ((now / 60) * 60) - ((MINUTES_KEPT - 1) * 60)
        oldest_hour = ((now / 3600) * 3600) - ((HOURS_KEPT - 1) * 3600)
        data["minutes"].delete_if { |t, _| t.to_i < oldest_minute }
        data["hours"].delete_if { |t, _| t.to_i < oldest_hour }
      end

      def build_report(data)
        {
          source_id: data["id"],
          histogram_bounds_ms: HISTOGRAM_BOUNDS_MS,
          minutes: data["minutes"].sort_by { |t, _| t.to_i }.map do |t, c|
            { t: iso(t), count: c["count"], errors: c["errors"], slow: c["slow"],
              total_ms: c["total_ms"], max_ms: c["max_ms"], histogram: c["hist"] }
          end,
          hours: data["hours"].sort_by { |t, _| t.to_i }.map do |t, bucket|
            {
              t: iso(t),
              endpoints: bucket["endpoints"].values.sort_by { |e| -e["total_ms"].to_f }.map do |e|
                { name: e["name"], method: e["method"], count: e["count"], errors: e["errors"], slow: e["slow"],
                  total_ms: e["total_ms"], max_ms: e["max_ms"], db_ms: e["db_ms"].to_f, view_ms: e["view_ms"].to_f,
                  histogram: e["hist"] }
              end,
              exceptions: bucket["exceptions"].map do |fp, x|
                { fingerprint: fp, class: x["class"], message: x["message"], location: x["location"],
                  backtrace: x["backtrace"], endpoint: x["endpoint"], source: x["source"], count: x["count"],
                  first_at: iso(x["first_at"]), last_at: iso(x["last_at"]) }
              end.sort_by { |x| -x[:count].to_i },
              exceptions_dropped: bucket["exceptions_dropped"].to_i
            }
          end
        }
      end

      def iso(epoch)
        Time.at(epoch.to_i).utc.iso8601
      end

      def deep_copy(data)
        JSON.parse(JSON.generate(data))
      end

      def app_line?(line, app_root)
        line.start_with?("#{app_root}/") && !line.include?("/vendor/") && !line.include?("/gems/")
      end

      def relative(line, app_root)
        line.delete_prefix("#{app_root}/")
      end

      # ".../gems/3.4.0/gems/activerecord-8.0.2/lib/x.rb:1" -> "activerecord-8.0.2/lib/x.rb:1"
      def shorten_gem_path(line)
        line.sub(%r{\A.*/gems/(?=[^/]+-\d[^/]*/)}, "")
      end
    end
  end
end
