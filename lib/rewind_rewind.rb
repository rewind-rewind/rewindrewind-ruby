# frozen_string_literal: true

require_relative "rewind_rewind/version"
require_relative "rewind_rewind/configuration"
require_relative "rewind_rewind/client"
require_relative "rewind_rewind/rack"
require_relative "rewind_rewind/feedback"

# RewindRewind Ruby SDK.
#
# The module-level API is a thin, thread-safe facade over a single configured
# {Client}. It is deliberately framework-agnostic: it requires only the Ruby
# standard library and knows nothing about Rails. Rails apps should instead use
# the `rewind_rewind-rails` gem, which depends on this one and auto-wires the
# Railtie. Plain Ruby / Sinatra / Roda apps use this gem directly (the pure
# {RewindRewind::Rack} middleware ships here).
#
# @example Plain Ruby
#   require "rewind_rewind"
#
#   RewindRewind.configure do |config|
#     config.api_key     = ENV["REWINDREWIND_PROJECT_KEY"]
#     config.environment = "production"
#     config.release     = ENV["GIT_SHA"]
#   end
#
#   begin
#     do_work!
#   rescue => e
#     RewindRewind.capture_exception(e, tags: { worker: "ingest" })
#     raise
#   end
module RewindRewind
  class << self
    # Configure (or reconfigure) the global client.
    #
    # @yieldparam config [RewindRewind::Configuration]
    # @return [RewindRewind::Configuration]
    def configure
      mutex.synchronize do
        previous = @client
        @configuration = Configuration.new
        yield @configuration if block_given?
        @client = @configuration.usable? ? Client.new(@configuration) : nil
        previous&.close
        install_exit_flush
        @configuration
      end
    end

    # @return [RewindRewind::Configuration] the current (or default) config.
    def configuration
      @configuration ||= Configuration.new
    end

    # @return [RewindRewind::Client, nil] the active client, if usable.
    def client
      @client
    end

    # @return [Boolean] whether a usable client is configured.
    def configured?
      !@client.nil?
    end

    # Report an exception. It is queued for the background worker unless
    # `sync: true` is passed. No-ops (returning false) when unconfigured, and
    # never raises into the caller.
    #
    # @see RewindRewind::Client#capture_exception
    # @return [Boolean]
    def capture_exception(exception, **options)
      return false unless configured?

      @client.capture_exception(exception, **options)
    rescue StandardError => e
      log_internal_failure(:capture_exception, e)
      false
    end

    # Report a product/analytics event. It is queued for the background worker
    # unless `sync: true` is passed; pass a stable `event_id:` when retrying.
    #
    # @see RewindRewind::Client#capture_event
    # @return [Boolean]
    def capture_event(type, **options)
      return false unless configured?

      @client.capture_event(type, **options)
    rescue StandardError => e
      log_internal_failure(:capture_event, e)
      false
    end

    def submit_feedback(**answer)
      FeedbackClient.new.submit_feedback(**answer)
    end

    def current_feedback(**identity)
      FeedbackClient.new.current_feedback(**identity)
    end

    def identify(**options)
      return false unless configured?

      @client.identify(**options)
    rescue StandardError => e
      log_internal_failure(:identify, e)
      false
    end

    # Wait for queued captures to be delivered.
    # @param timeout [Numeric, nil] seconds; defaults to `shutdown_timeout`.
    # @return [Boolean] true when the queue emptied in time (or nothing is configured).
    def flush(timeout = nil)
      client = @client
      client.nil? || client.flush(timeout)
    rescue StandardError => e
      log_internal_failure(:flush, e)
      false
    end

    # Mark an exception and every exception in its `cause` chain as already
    # reported, so that a second capture path can skip it. Rails reports one
    # request failure twice: the Rack middleware sees the
    # ActionView::Template::Error wrapper, while Rails.error receives the
    # unwrapped cause. Marking the chain makes either order one capture.
    # Defensive: some exception objects are frozen or otherwise reject ivar
    # mutation, so any failure is swallowed.
    #
    # @param error [Object] the exception object
    # @return [void]
    def mark_reported!(error)
      cause_chain(error).each do |link|
        link.instance_variable_set(:@__rewind_rewind_reported, true)
      rescue StandardError, FrozenError
        nil
      end
      nil
    end

    # @param error [Object] the exception object
    # @return [Boolean] whether {#mark_reported!} has tagged this object or any
    #   exception in its `cause` chain.
    def already_reported?(error)
      cause_chain(error).any? { |link| link.instance_variable_get(:@__rewind_rewind_reported) }
    rescue StandardError
      false
    end

    # Reset all state. Primarily a test helper.
    # @return [void]
    def reset!
      mutex.synchronize do
        @client&.close(0)
        @configuration = nil
        @client = nil
      end
    end

    private

    # Deliver what is still queued when the process exits, for up to
    # `shutdown_timeout` seconds. Registered once; a forked child inherits it
    # and flushes its own queue.
    def install_exit_flush
      return if @exit_flush_installed

      @exit_flush_installed = true
      at_exit { @client&.close }
    end

    def mutex
      @mutex ||= Mutex.new
    end

    CAUSE_CHAIN_LIMIT = 10

    def cause_chain(error)
      chain = []
      current = error
      while current.is_a?(Exception) && chain.length < CAUSE_CHAIN_LIMIT && !chain.include?(current)
        chain << current
        current = current.cause
      end
      chain
    end

    def log_internal_failure(context, error)
      logger = configuration.logger
      return unless logger.respond_to?(:warn)

      logger.warn("[RewindRewind] #{context} failed: #{error.class}: #{error.message}")
    rescue StandardError
      nil
    end
  end
end
