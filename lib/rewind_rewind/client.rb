# frozen_string_literal: true

require "digest"
require "securerandom"

require_relative "backtrace"
require_relative "transport"
require_relative "worker"

module RewindRewind
  # Payload assembly and delivery for the RewindRewind ingest API.
  #
  # A Client is framework-agnostic: it depends only on a {Configuration} and the
  # Ruby standard library. Capture methods never raise into the caller — any
  # transport or serialisation failure is swallowed and logged.
  #
  # Captures are sent by a background {Worker}, so the caller never waits on
  # the network. Pass `sync: true` when the caller needs to know the outcome
  # (for example a job that retries a delivery until it lands). Every capture
  # carries an `event_id`; the server stores one copy per id, so any retry is
  # safe.
  class Client
    EXCEPTIONS_PATH = "/v1/exceptions"
    EVENTS_PATH     = "/v1/events"
    PLATFORM        = "ruby"
    MAX_FRAMES      = 50
    UUID_PATTERN    = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

    # Replacement value written in place of a redacted sensitive field.
    FILTERED = "[FILTERED]"

    # Payload bags that carry caller-supplied data and are therefore run through
    # the sensitive-field scrubber before being POSTed. Everything else in the
    # payload is SDK-controlled metadata.
    SCRUBBED_KEYS = %i[extra tags identity request properties].freeze

    # @return [RewindRewind::Configuration]
    attr_reader :configuration

    def initialize(configuration)
      @configuration = configuration
      @transport = Transport.new(configuration)
      @worker = Worker.new(configuration, @transport)
    end

    # Wait for queued captures to be delivered.
    # @param timeout [Numeric, nil] seconds; defaults to `shutdown_timeout`.
    # @return [Boolean] true when the queue emptied in time.
    def flush(timeout = nil)
      @worker.flush(timeout || configuration.shutdown_timeout)
    end

    # Flush, then stop the worker threads. The client sends nothing after this.
    def close(timeout = nil)
      @worker.close(timeout || configuration.shutdown_timeout)
      @transport.close
    end

    # Capture a Ruby exception (or any object responding to #message/#backtrace).
    #
    # @param exception [Exception]
    # @param level [String] severity, defaults to "error"
    # @param fingerprint [String, Array, nil] optional dedupe override
    # @param tags [Hash] merged over the configured tags
    # @param extra [Hash] arbitrary structured context
    # @param identity [Hash, nil] {id:, email:} (other keys allowed)
    # @param request [Hash, nil] request context (method/path/url/...)
    # @param environment [String, nil] per-call environment override
    # @param release [String, nil] per-call release override
    # @param event_id [String, nil] see {#capture_event}
    # @param sync [Boolean] see {#capture_event}
    # @return [Boolean] see {#capture_event} (never raises)
    def capture_exception(exception, level: "error", fingerprint: nil, tags: {},
                          extra: {}, identity: nil, request: nil, environment: nil,
                          release: nil, event_id: nil, sync: false)
      if excluded_exception?(exception)
        log_dropped(exception)
        return false
      end

      payload = {
        event_id: resolve_event_id(event_id),
        timestamp: now_ms,
        environment: resolve_environment(environment),
        release: release || configuration.release,
        platform: PLATFORM,
        level: (level || "error").to_s,
        message: message_for(exception),
        fingerprint: normalize_fingerprint(fingerprint),
        exception: {
          type: exception_type(exception),
          value: message_for(exception),
          stacktrace: Backtrace.parse(safe_backtrace(exception), configuration, limit: MAX_FRAMES)
        },
        request: presence(request),
        identity: presence(identity),
        tags: merged_tags(tags),
        extra: presence(extra)
      }

      deliver(EXCEPTIONS_PATH, payload, sync)
    rescue StandardError => e
      log_failure(:capture_exception, e)
      false
    end

    # Capture a product/analytics event.
    #
    # @param type [String] event name (REQUIRED)
    # @param event_id [String, nil] a stable id for this event, such as the id
    #   of the record a job is delivering. Every send of the same id is stored
    #   once, so a job may retry freely. A UUID is sent as is; any other value
    #   is hashed to one. Defaults to a new random UUID per capture.
    # @param sync [Boolean] send on the calling thread and report the outcome,
    #   instead of queueing for the background worker.
    # @return [Boolean] with `sync: false`, whether the capture was queued;
    #   with `sync: true`, whether the server accepted it (never raises)
    def capture_event(type, properties: {}, identity_id: nil, anonymous_id: nil,
                      source: nil, environment: nil, release: nil, event_id: nil, sync: false)
      raise ArgumentError, "event type is required" if blank?(type)

      payload = {
        event_id: resolve_event_id(event_id),
        type: type.to_s,
        environment: resolve_environment(environment),
        release: release || configuration.release,
        identity_id: identity_id,
        anonymous_id: anonymous_id,
        source: source,
        properties: merged_tags(properties)
      }

      deliver(EVENTS_PATH, payload, sync)
    rescue StandardError => e
      log_failure(:capture_event, e)
      false
    end

    # Link a CRM lead. Identity capture remains per-request for thread safety.
    def identify(email:, identity_id:, org_id: nil, sync: false)
      deliver("/v1/identify", { email: email, identityId: identity_id, orgId: org_id }, sync)
    rescue StandardError => e
      log_failure(:identify, e)
      false
    end

    private

    # True when the exception (or any of its ancestors), or anything in its
    # `cause` chain (and their ancestors), has a fully-qualified class NAME that
    # appears in the configured {Configuration#excluded_exceptions} list. The
    # ancestry walk means a subclass of an excluded class is also excluded; the
    # cause walk is defensive against wrappers that re-raise a framework 4xx as
    # their own type. Matching is by name string, so the listed classes need not
    # be defined (loaded) in this process.
    def excluded_exception?(exception)
      excluded = configuration.excluded_exceptions
      return false if excluded.nil? || excluded.empty?

      list = excluded.map(&:to_s)
      seen = {}
      current = exception
      while current
        break if seen[current.object_id]

        seen[current.object_id] = true
        return true if ancestry_excluded?(current, list)

        current = current.respond_to?(:cause) ? current.cause : nil
      end
      false
    rescue StandardError
      false
    end

    def ancestry_excluded?(exception, list)
      klass = exception.is_a?(Exception) ? exception.class : exception.class
      klass.ancestors.any? do |ancestor|
        ancestor.respond_to?(:name) && list.include?(ancestor.name)
      end
    rescue StandardError
      false
    end

    def log_dropped(exception)
      logger = configuration.logger
      return unless logger.respond_to?(:debug)

      logger.debug("[RewindRewind] dropped excluded exception #{exception_type(exception)}")
    rescue StandardError
      nil
    end

    def deliver(path, payload, sync)
      body = scrub_payload(compact(payload))
      return @worker.enqueue(path, body) unless sync || configuration.background_worker_threads.to_i <= 0

      result = @transport.post(path, body)
      log_failure(path, result.to_s) unless result.success?
      result.success?
    end

    # A caller's id is kept when it is a UUID, and otherwise hashed to one, so
    # an integer primary key works as well as a UUID.
    def resolve_event_id(value)
      return SecureRandom.uuid if blank?(value)

      id = value.to_s.strip
      return id.downcase if UUID_PATTERN.match?(id)

      hex = Digest::SHA256.hexdigest("rewind_rewind:event_id:#{id}")
      variant = ((hex[16].to_i(16) & 0x3) | 0x8).to_s(16)
      "#{hex[0, 8]}-#{hex[8, 4]}-8#{hex[13, 3]}-#{variant}#{hex[17, 3]}-#{hex[20, 12]}"
    end

    def resolve_environment(override)
      env = override.nil? || override.to_s.strip.empty? ? configuration.normalized_environment : override.to_s.strip
      raise ArgumentError, "environment is required" if env.empty?

      env[0, Configuration::MAX_ENVIRONMENT_LENGTH]
    end

    def merged_tags(extra)
      configuration.tags.merge(extra || {})
    end

    def exception_type(exception)
      exception.respond_to?(:class) ? exception.class.name : exception.class.to_s
    end

    def message_for(exception)
      if exception.respond_to?(:message)
        exception.message.to_s
      else
        exception.to_s
      end
    end

    def safe_backtrace(exception)
      exception.respond_to?(:backtrace) ? exception.backtrace : nil
    end

    def normalize_fingerprint(fingerprint)
      return nil if fingerprint.nil?

      Array(fingerprint).map(&:to_s).reject(&:empty?).then { |f| f.empty? ? nil : f }
    end

    def now_ms
      (Time.now.to_f * 1000).round
    end

    # Recursively drop nil values so optional fields are simply absent.
    def compact(value)
      case value
      when Hash
        value.each_with_object({}) do |(k, v), acc|
          compacted = compact(v)
          acc[k] = compacted unless compacted.nil?
        end
      when Array
        value.map { |v| compact(v) }
      else
        value
      end
    end

    # Redact sensitive values in the caller-supplied bags (extra/tags/identity/
    # request/properties) before they leave the process. SDK-controlled
    # metadata (message, level, stacktrace, ...) is left untouched.
    def scrub_payload(payload)
      pattern = configuration.sensitive_fields
      return payload if pattern.nil? || !payload.is_a?(Hash)

      payload.each_with_object({}) do |(key, value), acc|
        acc[key] = SCRUBBED_KEYS.include?(key) ? scrub(value, pattern) : value
      end
    end

    # Recursively walk hashes/arrays, replacing any hash value whose KEY matches
    # the denylist with FILTERED. Matching is by key name only, so intentional
    # attribution like identity[:id]/identity[:email] survives (they aren't on the list).
    def scrub(value, pattern)
      case value
      when Hash
        value.each_with_object({}) do |(k, v), acc|
          acc[k] = sensitive_key?(k, pattern) ? FILTERED : scrub(v, pattern)
        end
      when Array
        value.map { |v| scrub(v, pattern) }
      else
        value
      end
    end

    def sensitive_key?(key, pattern)
      pattern.match?(key.to_s)
    end

    def presence(value)
      return nil if value.nil?
      return nil if value.respond_to?(:empty?) && value.empty?

      value
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def log_failure(context, error)
      logger = configuration.logger
      return unless logger.respond_to?(:warn)

      detail = error.is_a?(Exception) ? "#{error.class}: #{error.message}" : error.to_s
      logger.warn("[RewindRewind] #{context} failed: #{detail}")
    rescue StandardError
      nil
    end
  end
end
