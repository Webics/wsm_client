# frozen_string_literal: true

require "digest"

module WsmClient
  module Collectors
    # Parses Gemfile.lock and Gemfile to build a fingerprinted dependency inventory
    # for outdated gem detection and CVE auditing.
    class Dependencies
      def initialize(app_root:)
        @app_root = app_root
        @fingerprint_cache = nil
      end

      # SHA-256 of Gemfile.lock, recomputed only when the file's mtime or size changes.
      def fingerprint
        lockfile_path = File.join(@app_root, "Gemfile.lock")
        stat = File.stat(lockfile_path)
        cache_key = [stat.mtime, stat.size]
        return @fingerprint_cache[1] if @fingerprint_cache&.first == cache_key

        sha = Digest::SHA256.file(lockfile_path).hexdigest
        @fingerprint_cache = [cache_key, sha]
        sha
      rescue SystemCallError
        nil
      end

      def collect
        lockfile_path = File.join(@app_root, "Gemfile.lock")
        return nil unless File.file?(lockfile_path)

        raw_lockfile = File.read(lockfile_path)
        sha = Digest::SHA256.hexdigest(raw_lockfile)
        declared = parse_gemfile_declarations(File.join(@app_root, "Gemfile"))
        parsed = parse_lockfile(raw_lockfile, declared)

        {
          lockfile_sha256: sha,
          ruby_version: RUBY_VERSION,
          lockfile_ruby_version: parsed[:ruby_version],
          bundler_version: parsed[:bundler_version],
          rails_version: parsed[:rails_version],
          gems: parsed[:gems]
        }
      rescue StandardError => e
        {
          error: "#{e.class}: #{e.message}"[0, 300]
        }
      end

      private

      def parse_lockfile(raw_lockfile, declared)
        require "bundler"
        parser = ::Bundler::LockfileParser.new(raw_lockfile)
        direct_deps = parser.dependencies.keys.to_h { |k| [k.to_s, true] }

        gems = parser.specs.map do |spec|
          name = spec.name.to_s
          {
            name: name,
            version: spec.version.to_s,
            direct: direct_deps.key?(name) || declared.key?(name),
            groups: declared.fetch(name, []),
            source: summarize_source(spec.source)
          }
        end.sort_by { |g| g[:name] }

        rails_spec = gems.find { |g| g[:name] == "rails" }

        {
          ruby_version: parser.ruby_version&.to_s,
          bundler_version: parser.bundler_version&.to_s,
          rails_version: rails_spec ? rails_spec[:version] : nil,
          gems: gems
        }
      end

      def summarize_source(source)
        return "rubygems" if source.nil?

        str = source.to_s
        if str.include?("rubygems")
          "rubygems"
        elsif str.start_with?("http") || str.include?("git")
          str.gsub(%r{(https?://)[^/@]+@}, '\1[REDACTED]@')[0, 120]
        else
          str[0, 80]
        end
      end

      # Lightweight static scan of Gemfile to capture declared groups without evaluating arbitrary Ruby.
      def parse_gemfile_declarations(gemfile_path)
        return {} unless File.file?(gemfile_path)

        declared = Hash.new { |h, k| h[k] = [] }
        group_stack = []

        File.foreach(gemfile_path) do |line|
          stripped = line.strip
          next if stripped.empty? || stripped.start_with?("#")

          if stripped =~ /\Agroup\s+(.+?)\s+do\b/
            groups = Regexp.last_match(1).scan(/:(\w+)|['"](\w+)['"]/).flatten.compact
            group_stack.push(groups)
          elsif stripped == "end" && !group_stack.empty?
            group_stack.pop
          elsif stripped =~ /\Agem\s+['"]([^'"]+)['"]/
            gem_name = Regexp.last_match(1)
            inline_groups = []
            if stripped =~ /groups?:\s*\[([^\]]+)\]/
              inline_groups = Regexp.last_match(1).scan(/:(\w+)|['"](\w+)['"]/).flatten.compact
            elsif stripped =~ /group:\s*(?::(\w+)|['"](\w+)['"])/
              inline_groups = [Regexp.last_match(1) || Regexp.last_match(2)]
            end
            active_groups = (group_stack.flatten + inline_groups).uniq
            declared[gem_name] = active_groups.empty? ? ["default"] : active_groups
          end
        end

        declared
      rescue StandardError
        {}
      end
    end
  end
end
