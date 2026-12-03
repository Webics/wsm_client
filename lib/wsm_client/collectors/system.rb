# frozen_string_literal: true

require "open3"
require "socket"

module WsmClient
  module Collectors
    class System
      def initialize(app_root: Dir.pwd)
        @app_root = app_root
        @prev_cpu_sample = nil
        @cpu_mutex = Mutex.new
      end

      def collect
        {
          hostname: Socket.gethostname,
          os: RUBY_PLATFORM,
          cpu_percent: collect_cpu_percent,
          load_average: collect_load_average,
          memory: collect_memory,
          disk: collect_disk,
          uptime_seconds: collect_uptime
        }
      rescue StandardError => e
        { error: e.message, hostname: Socket.gethostname, os: RUBY_PLATFORM }
      end

      private

      def linux?
        File.exist?("/proc/stat") && File.exist?("/proc/meminfo")
      end

      def collect_cpu_percent
        return collect_linux_cpu_percent if linux?

        collect_macos_cpu_percent
      rescue StandardError
        nil
      end

      def collect_linux_cpu_percent
        @cpu_mutex.synchronize do
          sample = read_proc_stat_cpu
          return nil unless sample

          prev = @prev_cpu_sample
          @prev_cpu_sample = sample

          unless prev
            sleep 0.05
            next_sample = read_proc_stat_cpu
            return nil unless next_sample

            prev = sample
            sample = next_sample
            @prev_cpu_sample = sample
          end

          total_diff = sample[:total] - prev[:total]
          idle_diff = sample[:idle] - prev[:idle]
          return 0.0 if total_diff <= 0

          (((total_diff - idle_diff).to_f / total_diff) * 100.0).round(2)
        end
      end

      def read_proc_stat_cpu
        first_line = File.open("/proc/stat", &:gets)
        return nil unless first_line&.start_with?("cpu ")

        values = first_line.split[1..].map(&:to_i)
        idle = values[3].to_i + values[4].to_i # idle + iowait
        total = values.sum
        { total: total, idle: idle }
      end

      def collect_macos_cpu_percent
        out, status = Open3.capture2("ps", "-A", "-o", "%cpu")
        return nil unless status.success?

        total_cpu = out.lines.drop(1).sum { |l| l.strip.to_f }
        cores = collect_cpu_cores
        return total_cpu.round(2) if cores <= 0

        [(total_cpu / cores).round(2), 100.0].min
      end

      def collect_cpu_cores
        out, status = Open3.capture2("sysctl", "-n", "hw.ncpu")
        status.success? ? out.strip.to_i : 1
      rescue StandardError
        1
      end

      def collect_load_average
        if File.exist?("/proc/loadavg")
          parts = File.read("/proc/loadavg").split
          return {
            "1m" => parts[0].to_f.round(2),
            "5m" => parts[1].to_f.round(2),
            "15m" => parts[2].to_f.round(2)
          }
        end

        out, status = Open3.capture2("sysctl", "-n", "vm.loadavg")
        return nil unless status.success?

        nums = out.scan(/\d+\.\d+/).map(&:to_f)
        return nil if nums.size < 3

        { "1m" => nums[0].round(2), "5m" => nums[1].round(2), "15m" => nums[2].round(2) }
      rescue StandardError
        nil
      end

      def collect_memory
        return collect_linux_memory if linux?

        collect_macos_memory
      rescue StandardError
        nil
      end

      def collect_linux_memory
        info = {}
        File.foreach("/proc/meminfo") do |line|
          if line =~ /\A(\w+):\s+(\d+)\s+kB/
            info[Regexp.last_match(1)] = Regexp.last_match(2).to_i
          end
        end

        total_kb = info["MemTotal"].to_i
        return nil if total_kb <= 0

        available_kb = info["MemAvailable"] || (info["MemFree"].to_i + info["Buffers"].to_i + info["Cached"].to_i)
        used_kb = [total_kb - available_kb, 0].max
        swap_total_kb = info["SwapTotal"].to_i
        swap_free_kb = info["SwapFree"].to_i

        {
          total_mb: (total_kb / 1024.0).round(1),
          used_mb: (used_kb / 1024.0).round(1),
          available_mb: (available_kb / 1024.0).round(1),
          used_percent: ((used_kb.to_f / total_kb) * 100.0).round(2),
          swap_total_mb: (swap_total_kb / 1024.0).round(1),
          swap_used_mb: ([swap_total_kb - swap_free_kb, 0].max / 1024.0).round(1)
        }
      end

      def collect_macos_memory
        total_out, st1 = Open3.capture2("sysctl", "-n", "hw.memsize")
        vm_out, st2 = Open3.capture2("vm_stat")
        return nil unless st1.success? && st2.success?

        total_bytes = total_out.strip.to_i
        return nil if total_bytes <= 0

        page_size = vm_out[/page size of (\d+) bytes/, 1]&.to_i || 4096
        pages = {}
        vm_out.each_line do |line|
          if line =~ /\A(.+?):\s+(\d+)\./
            pages[Regexp.last_match(1).strip] = Regexp.last_match(2).to_i
          end
        end

        used_pages = pages["Pages active"].to_i + pages["Pages wired down"].to_i +
                     pages["Pages occupied by compressor"].to_i
        used_bytes = used_pages * page_size
        available_bytes = [total_bytes - used_bytes, 0].max

        {
          total_mb: (total_bytes / 1_048_576.0).round(1),
          used_mb: (used_bytes / 1_048_576.0).round(1),
          available_mb: (available_bytes / 1_048_576.0).round(1),
          used_percent: ((used_bytes.to_f / total_bytes) * 100.0).round(2)
        }
      end

      def collect_disk
        target = File.exist?(@app_root) ? @app_root : "/"
        out, status = Open3.capture2("df", "-kP", target)
        return nil unless status.success?

        line = out.lines[1]
        return nil unless line

        parts = line.split
        total_kb = parts[1].to_i
        used_kb = parts[2].to_i
        avail_kb = parts[3].to_i
        mount = parts[5]
        return nil if total_kb <= 0

        {
          mount: mount,
          total_gb: (total_kb / 1_048_576.0).round(2),
          used_gb: (used_kb / 1_048_576.0).round(2),
          available_gb: (avail_kb / 1_048_576.0).round(2),
          used_percent: ((used_kb.to_f / total_kb) * 100.0).round(2)
        }
      rescue StandardError
        nil
      end

      def collect_uptime
        if File.exist?("/proc/uptime")
          return File.read("/proc/uptime").split.first.to_i
        end

        out, status = Open3.capture2("sysctl", "-n", "kern.boottime")
        return nil unless status.success?

        boot_sec = out[/sec = (\d+)/, 1]&.to_i
        boot_sec ? (Time.now.to_i - boot_sec) : nil
      rescue StandardError
        nil
      end
    end
  end
end
