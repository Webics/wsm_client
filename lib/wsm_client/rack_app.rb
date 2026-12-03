# frozen_string_literal: true

require "json"
require "uri"

module WsmClient
  # Lightweight Rack endpoint exposing the exact same `/snapshot` and `/commands` API
  # as WsmClient::Engine (useful for plain Rack apps or lightweight containers).
  #
  # `mount_path:` is intentionally required so no default endpoint path is exposed
  # in the gem's public source code.
  class RackApp
    def initialize(mount_path:, trust_proxy: false)
      normalized = mount_path.to_s.strip
      normalized = "/#{normalized}" unless normalized.empty? || normalized.start_with?("/")
      normalized = normalized.sub(%r{/+\z}, "")

      if normalized.empty? || normalized == "/"
        raise ArgumentError, "mount_path must be a non-root path (e.g. '/internal/wsm')"
      end

      @mount_path = normalized
      @trust_proxy = !!trust_proxy
    end

    attr_reader :mount_path

    def call(env)
      method = env["REQUEST_METHOD"].to_s.upcase
      script_name = env["SCRIPT_NAME"].to_s
      path_info = env["PATH_INFO"].to_s
      full_path = "#{script_name}#{path_info}"
      query = URI.decode_www_form(env["QUERY_STRING"].to_s).to_h
      body = env["rack.input"] ? env["rack.input"].read.to_s : ""
      remote_ip = extract_remote_ip(env)

      headers = {
        "x-wsm-server-id" => env["HTTP_X_WSM_SERVER_ID"],
        "x-wsm-timestamp" => env["HTTP_X_WSM_TIMESTAMP"],
        "x-wsm-nonce" => env["HTTP_X_WSM_NONCE"],
        "x-wsm-signature" => env["HTTP_X_WSM_SIGNATURE"]
      }

      if method == "GET" && full_path == "/up"
        return json_response(200, { status: "ok" })
      end

      subpath = extract_subpath(full_path)
      unless (method == "GET" && subpath == "/snapshot") || (method == "POST" && subpath == "/commands")
        return json_response(404, { error: "Not found" })
      end

      WsmClient.request_verifier.verify!(
        method: method,
        path: full_path,
        body: body,
        headers: headers,
        remote_ip: remote_ip
      )

      if method == "GET" && subpath == "/snapshot"
        include_deps = query["include_dependencies"] == "true"
        snapshot = WsmClient.snapshot_collector.collect(include_dependencies: include_deps)
        json_response(200, snapshot)
      else
        payload = body.empty? ? {} : JSON.parse(body)
        result = WsmClient.command_dispatcher.dispatch(payload)
        status = result.status == "rejected" ? 403 : 200
        json_response(status, result.to_h)
      end
    rescue WsmClient::AuthenticationError => e
      json_response(401, { error: e.message })
    rescue WsmClient::ConfigurationError => e
      WsmClient.configuration.logger.error("WsmClient configuration error: #{e.message}")
      json_response(503, { error: "WsmClient is not properly configured" })
    rescue JSON::ParserError
      json_response(400, { error: "Invalid JSON payload" })
    rescue StandardError => e
      WsmClient.configuration.logger.error("WsmClient::RackApp error: #{e.class}: #{e.message}")
      json_response(500, { error: "Internal server error" })
    end

    private

    def extract_subpath(full_path)
      return nil unless full_path.start_with?("#{@mount_path}/")

      full_path.delete_prefix(@mount_path)
    end

    def extract_remote_ip(env)
      if @trust_proxy && env["HTTP_X_FORWARDED_FOR"] && !env["HTTP_X_FORWARDED_FOR"].to_s.strip.empty?
        env["HTTP_X_FORWARDED_FOR"].to_s.split(",").first.to_s.strip
      else
        env["REMOTE_ADDR"]
      end
    end

    def json_response(status, payload)
      body = JSON.generate(payload)
      [status, { "content-type" => "application/json", "content-length" => body.bytesize.to_s }, [body]]
    end
  end
end
