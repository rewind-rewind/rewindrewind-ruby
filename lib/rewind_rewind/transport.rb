# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"

module RewindRewind
  # HTTP transport for the ingest API.
  #
  # Each thread keeps one keep-alive connection to the endpoint, so the
  # background worker (and a job thread that sends synchronously) pays for the
  # TCP and TLS handshakes once instead of on every capture. Every payload
  # carries an `event_id`, which makes a POST safe to repeat: a request that
  # fails on a connection the server already closed is sent again once on a
  # new connection.
  class Transport
    # The outcome of one POST. `status` is nil when no HTTP response arrived.
    Result = Struct.new(:status, :retry_after, :error, keyword_init: true) do
      def success?
        !status.nil? && status.between?(200, 299)
      end

      # Worth trying again later: no response, a rate limit, or a server error.
      def retryable?
        status.nil? || status == 429 || status >= 500
      end

      def to_s
        status.nil? ? "#{error.class}: #{error.message}" : "server returned #{status}"
      end
    end

    STALE_CONNECTION_ERRORS = [EOFError, IOError, Errno::ECONNRESET, Errno::EPIPE, Errno::ECONNABORTED].freeze
    KEEP_ALIVE_SECONDS = 30

    def initialize(configuration)
      @configuration = configuration
      @thread_key = :"rewind_rewind_http_#{object_id}"
    end

    # @return [Result]
    def post(path, body)
      uri = URI.parse("#{@configuration.endpoint}#{path}")
      request = Net::HTTP::Post.new(uri)
      request["Authorization"] = "Bearer #{@configuration.api_key}"
      request["Content-Type"]  = "application/json"
      request["User-Agent"]    = "rewind_rewind-ruby/#{RewindRewind::VERSION}"
      request.body = JSON.generate(body)

      response = send_request(uri, request)
      Result.new(status: response.code.to_i, retry_after: retry_after(response))
    rescue StandardError => e
      Result.new(error: e)
    end

    # Close this thread's connection, if it has one.
    def close
      http = Thread.current[@thread_key]
      Thread.current[@thread_key] = nil
      http&.finish if http&.started?
    rescue StandardError
      nil
    end

    private

    def send_request(uri, request)
      reused = connection_open?
      begin
        connection(uri).request(request)
      rescue *STALE_CONNECTION_ERRORS
        close
        raise unless reused

        connection(uri).request(request)
      end
    end

    def connection_open?
      http = Thread.current[@thread_key]
      !http.nil? && http.started? && http.instance_variable_get(:@rewind_rewind_pid) == Process.pid
    end

    # A connection inherited from a parent process shares its socket, so a
    # forked child opens its own.
    def connection(uri)
      return Thread.current[@thread_key] if connection_open?

      Thread.current[@thread_key] = nil
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      if http.use_ssl?
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.min_version = OpenSSL::SSL::TLS1_2_VERSION
      end
      http.open_timeout = @configuration.timeout
      http.read_timeout = @configuration.timeout
      http.write_timeout = @configuration.timeout if http.respond_to?(:write_timeout=)
      http.keep_alive_timeout = KEEP_ALIVE_SECONDS
      http.start
      http.instance_variable_set(:@rewind_rewind_pid, Process.pid)
      Thread.current[@thread_key] = http
    end

    def retry_after(response)
      value = response["Retry-After"]
      return nil if value.nil?

      seconds = Float(value, exception: false)
      seconds&.positive? ? seconds : nil
    end
  end
end
