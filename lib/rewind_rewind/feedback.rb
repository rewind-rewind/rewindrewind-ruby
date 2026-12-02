require "net/http"
require "json"

module RewindRewind
  class FeedbackError < StandardError
    attr_reader :code, :status, :current_revision

    def initialize(message, code, status = nil, current_revision = nil)
      super(message)
      @code = code
      @status = status
      @current_revision = current_revision
    end
  end

  class FeedbackClient
    def initialize(config = RewindRewind.configuration)
      @config = config
      unless config.admin_key.to_s.start_with?("rr_") && !config.project_id.to_s.strip.empty?
        raise FeedbackError.new("Feedback requires an account admin key and project ID.", "configuration_error")
      end
    end

    def submit_feedback(provenance:, **answer)
      defaults = { environment: @config.environment, release: @config.release }.compact
      request(Net::HTTP::Post, body: answer.merge(provenance: defaults.merge(provenance.transform_keys(&:to_sym))))
    end

    def current_feedback(output_kind:, output_id:, identity_id:, target_key: nil)
      request(Net::HTTP::Get, suffix: "/current", query: { output_kind: output_kind, output_id: output_id, identity_id: identity_id, target_key: target_key }.compact)
    end

    private

    def request(method, suffix: "", query: nil, body: nil)
      project = URI.encode_www_form_component(@config.project_id)
      uri = URI("#{@config.endpoint}/api/projects/#{project}/feedback#{suffix}")
      uri.query = URI.encode_www_form(query) if query
      req = method.new(uri)
      req["Authorization"] = "Bearer #{@config.admin_key}"
      req["Content-Type"] = "application/json"
      req.body = JSON.generate(body) if body
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = http.read_timeout = @config.timeout
      response = http.start { |connection| connection.request(req) }
      data = JSON.parse(response.body)
      unless response.is_a?(Net::HTTPSuccess)
        raise FeedbackError.new(data.dig("error", "message") || "HTTP #{response.code}", data.dig("error", "code") || "http_error", response.code.to_i, data["current_revision"])
      end
      data
    rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, JSON::ParserError => e
      raise FeedbackError.new(e.message, "transport_error")
    end
  end
end
