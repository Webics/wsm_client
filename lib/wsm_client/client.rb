# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"

module WsmClient
  class Client
    def initialize(config:)
      @config = config
      @signer = Crypto::HmacSigner.new(server_id: config.server_id, api_secret: config.api_secret)
    end

    def post_heartbeat(payload)
      post_json("/api/v1/heartbeat", payload)
    end

    def post_command_result(command_id, result_payload)
      post_json("/api/v1/commands/#{URI.encode_uri_component(command_id.to_s)}/result", result_payload)
    end

    def post_deploy(deploy_payload)
      post_json("/api/v1/deploys", deploy_payload)
    end

    private

    def post_json(path, payload)
      endpoint = @config.endpoint.to_s.strip
      raise ConfigurationError, "endpoint is required (set config.endpoint or WSM_ENDPOINT)" if endpoint.empty?

      base_uri = URI.parse(endpoint.sub(%r{/+\z}, ""))
      full_path = "#{base_uri.path}#{path}"
      uri = base_uri.dup
      uri.path = full_path

      body = JSON.generate(payload)
      headers = @signer.headers_for(method: "POST", path: full_path, body: body)

      request = Net::HTTP::Post.new(uri.request_uri)
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json"
      request["User-Agent"] = "wsm_client/#{WsmClient::VERSION}"
      headers.each { |k, v| request[k] = v }
      request.body = body

      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = @config.http_open_timeout
      http.read_timeout = @config.http_read_timeout

      if uri.scheme == "https"
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.min_version = OpenSSL::SSL::TLS1_2_VERSION
      end

      response = http.request(request)
      handle_response(response)
    rescue AuthenticationError, ConfigurationError
      raise
    rescue StandardError => e
      raise TransportError, "HTTP POST #{path} failed: #{e.class}: #{e.message}"
    end

    def handle_response(response)
      code = response.code.to_i
      parsed = parse_json_body(response.body)

      case code
      when 200..299
        parsed
      when 401, 403
        msg = parsed.is_a?(Hash) ? (parsed["error"] || response.body) : response.body
        raise AuthenticationError, "WSM rejected request (HTTP #{code}): #{msg}"
      else
        msg = parsed.is_a?(Hash) ? (parsed["error"] || response.body) : response.body
        raise TransportError, "WSM returned HTTP #{code}: #{msg}"
      end
    end

    def parse_json_body(body)
      return {} if body.nil? || body.strip.empty?

      JSON.parse(body)
    rescue JSON::ParserError
      { "raw_body" => body[0, 500] }
    end
  end
end
