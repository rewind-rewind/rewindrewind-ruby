# frozen_string_literal: true

require "uri"

module RewindRewind
  # Holds all tunable settings for a {RewindRewind::Client}.
  #
  # Defaults are read from the environment so that the gem works with zero
  # boilerplate in a containerised deploy, while still letting host apps
  # override anything explicitly via {RewindRewind.configure}.
  class Configuration
    DEFAULT_ENDPOINT = "https://rewindrewind.com"
    DEFAULT_TIMEOUT  = 5.0
    DEFAULT_BACKGROUND_WORKER_THREADS = 1
    DEFAULT_BACKGROUND_WORKER_MAX_QUEUE = 100
    DEFAULT_SHUTDOWN_TIMEOUT = 2.0
    DEFAULT_MAX_RETRIES = 2
    MAX_ENVIRONMENT_LENGTH = 64

    # Default denylist for sensitive-data scrubbing. Any hash value whose KEY
    # matches this (case-insensitively) is redacted before serialisation. Hosts
    # can extend or override this via {#sensitive_fields=}, or set it to nil to
    # disable scrubbing entirely.
    DEFAULT_SENSITIVE_FIELDS = /
      password|passwd|secret|token|authorization|auth|api[-_]?key|
      access[-_]?key|client[-_]?secret|cookie|session|credential|card|cvv|
      ssn|private[-_]?key
    /xi

    # Default denylist of exception class NAMES that are dropped before capture.
    # These are common non-actionable framework errors — almost always triggered
    # by malformed/hostile client requests (bots sending junk, 4xx routing/parse
    # failures) rather than bugs in the host application.
    #
    # Whether these are "noise" depends on YOUR application, so RewindRewind does
    # NOT drop any of them by default: silently dropping an exception that could
    # be actionable is the one thing we never do. This is a SUGGESTED opt-in
    # template — enable it when you know these are noise for your app:
    #
    #   config.excluded_exceptions = RewindRewind::Configuration::SUGGESTED_EXCLUDED_EXCEPTIONS
    #   # or append:
    #   config.excluded_exceptions += RewindRewind::Configuration::SUGGESTED_EXCLUDED_EXCEPTIONS
    #
    # Stored as plain strings (NOT constant references) on purpose: the core gem
    # must not require Rails or Rack to be loaded, and these classes may not be
    # defined in a given process. Matching is done by fully-qualified class name.
    SUGGESTED_EXCLUDED_EXCEPTIONS = [
      "ActionController::BadRequest",
      "ActionController::RoutingError",
      "ActionController::UnknownFormat",
      "ActionController::UnknownHttpMethod",
      "ActionController::InvalidAuthenticityToken",
      "ActionController::InvalidCrossOriginRequest",
      "ActionController::ParameterMissing",
      "ActionController::MethodNotAllowed",
      "ActionController::NotImplemented",
      "ActionDispatch::Http::MimeNegotiation::InvalidType",
      "ActionDispatch::Http::Parameters::ParseError",
      "Rack::Multipart::EmptyContentError",
      "Rack::QueryParser::ParameterTypeError",
      "Rack::QueryParser::InvalidParameterError",
      "ActiveRecord::RecordNotFound",
      "Sinatra::NotFound"
    ].freeze

    # Applied by default: nothing. Capture everything actionable and let triage
    # (snooze/ignore) happen where it is visible and reversible.
    DEFAULT_EXCLUDED_EXCEPTIONS = [].freeze

    # Hosts that may legitimately be addressed over plain http (the project key
    # never leaves the machine, so cleartext is acceptable for local dev).
    LOCALHOST_HOSTS = ["localhost", "127.0.0.1", "::1", "[::1]"].freeze

    # @return [String, nil] project key sent as `Authorization: Bearer <key>`.
    attr_accessor :api_key

    # @return [String] base URL, without a trailing slash.
    attr_accessor :admin_key, :project_id
    attr_reader :endpoint

    # @return [String] deploy environment (REQUIRED by the wire protocol).
    attr_accessor :environment

    # @return [String, nil] release identifier (e.g. a git SHA or version).
    attr_accessor :release

    # @return [Hash] tags merged into every captured payload.
    attr_accessor :tags

    # @return [Float] open/read timeout in seconds for one transport request.
    #   Captures are sent in the background, so this bounds a worker thread,
    #   not the caller.
    attr_accessor :timeout

    # @return [Integer] threads that send captures in the background. 0 sends
    #   each capture synchronously on the calling thread instead (for tests,
    #   or a process that must not start threads).
    attr_accessor :background_worker_threads

    # @return [Integer] captures that may wait for a worker thread. A capture
    #   made while the queue is full is dropped, never blocking the caller.
    attr_accessor :background_worker_max_queue

    # @return [Float] seconds the process waits at exit for queued captures.
    attr_accessor :shutdown_timeout

    # @return [Integer] extra attempts for a background delivery that got no
    #   answer, a 429, or a 5xx.
    attr_accessor :max_retries

    # @return [Boolean] master switch; when false nothing is sent.
    attr_accessor :enabled

    # @return [#warn, nil] logger used for swallowed transport errors.
    attr_accessor :logger

    # @return [Array<String>] absolute path prefixes considered "in app".
    attr_reader :project_root

    # @return [Regexp, nil] keys matching this are redacted in captured bags.
    #   nil disables scrubbing.
    attr_accessor :sensitive_fields

    # @return [Array<String>] exception class names (and their subclasses) that
    #   are dropped before capture. Defaults to {DEFAULT_EXCLUDED_EXCEPTIONS}.
    #   Assign to replace, or use `+=` to append. Set to `[]` to disable.
    attr_accessor :excluded_exceptions

    def initialize
      @api_key     = ENV["REWINDREWIND_PROJECT_KEY"] || ENV["REWINDREWIND_API_KEY"]
      @admin_key = ENV["REWINDREWIND_API_KEY"]
      @project_id = ENV["REWINDREWIND_PROJECT_ID"]
      @endpoint    = (ENV["REWINDREWIND_ENDPOINT"] || DEFAULT_ENDPOINT).sub(%r{/+\z}, "")
      @environment = ENV["REWINDREWIND_ENVIRONMENT"] || ENV["RACK_ENV"] || ENV["RAILS_ENV"]
      @release     = ENV["REWINDREWIND_RELEASE"]
      @tags        = {}
      @timeout     = (ENV["REWINDREWIND_TIMEOUT"] || DEFAULT_TIMEOUT).to_f
      @background_worker_threads =
        (ENV["REWINDREWIND_BACKGROUND_WORKER_THREADS"] || DEFAULT_BACKGROUND_WORKER_THREADS).to_i
      @background_worker_max_queue = DEFAULT_BACKGROUND_WORKER_MAX_QUEUE
      @shutdown_timeout = DEFAULT_SHUTDOWN_TIMEOUT
      @max_retries = DEFAULT_MAX_RETRIES
      @enabled     = true
      @logger      = nil
      @sensitive_fields = DEFAULT_SENSITIVE_FIELDS
      @excluded_exceptions = DEFAULT_EXCLUDED_EXCEPTIONS.dup
      self.project_root = ENV["REWINDREWIND_PROJECT_ROOT"] || infer_project_root
    end

    # Sets the ingest endpoint, validating the scheme/host so the project key
    # (sent as a Bearer token) is never transmitted in cleartext to an arbitrary
    # host. https is always allowed; http is allowed only for localhost.
    #
    # @raise [ArgumentError] if the URL is unparseable or not permitted.
    def endpoint=(value)
      normalized = value.to_s.sub(%r{/+\z}, "")
      validate_endpoint!(normalized)
      @endpoint = normalized
    end

    # Accepts a single path or a list of paths. Stored as absolute strings.
    def project_root=(value)
      @project_root = Array(value).flatten.compact.map { |p| File.expand_path(p.to_s) }
    end

    # The gem is usable only when it has somewhere to send data and is enabled
    # and supplied with the protocol-required environment.
    def usable?
      enabled && present?(api_key) && present?(environment)
    end

    # Validates the environment string against the wire protocol constraints,
    # truncating overly long values rather than rejecting a capture outright.
    def normalized_environment
      env = environment.to_s.strip
      env.length > MAX_ENVIRONMENT_LENGTH ? env[0, MAX_ENVIRONMENT_LENGTH] : env
    end

    private

    def validate_endpoint!(value)
      uri = URI.parse(value)
      scheme = uri.scheme&.downcase
      host = uri.host&.downcase

      case scheme
      when "https"
        nil
      when "http"
        unless LOCALHOST_HOSTS.include?(host)
          raise ArgumentError,
                "RewindRewind endpoint must use https (got http://#{uri.host}); " \
                "plain http is only allowed for localhost"
        end
      else
        raise ArgumentError,
              "RewindRewind endpoint must be an http(s) URL (got #{value.inspect})"
      end
    rescue URI::InvalidURIError
      raise ArgumentError, "RewindRewind endpoint is not a valid URL: #{value.inspect}"
    end

    def present?(value)
      !value.nil? && !value.to_s.strip.empty?
    end

    # Best-effort guess at the application root when the host doesn't set one.
    # Uses Bundler's gemfile dir if available, otherwise the process cwd.
    def infer_project_root
      if defined?(Bundler) && Bundler.respond_to?(:root)
        Bundler.root.to_s
      else
        Dir.pwd
      end
    rescue StandardError
      Dir.pwd
    end
  end
end
