# frozen_string_literal: true

module RewindRewind
  # Sends captures from a background thread, so the code that captures never
  # waits on the network. It is the same model as sentry-ruby's background
  # worker, built on the standard library alone: no job processor is needed.
  #
  # - The queue is bounded. When it is full, a capture is dropped and logged
  #   rather than blocking the caller or growing memory without limit.
  # - Threads start on the first capture, not at boot, and start again after a
  #   fork. A preforking server (Puma cluster, Unicorn) therefore gets its own
  #   worker in each child process.
  # - A delivery that gets no answer, a 429, or a 5xx is tried again with
  #   backoff. Every payload carries an `event_id`, so a retry after a slow
  #   answer that did arrive is stored only once.
  # - {#flush} waits for the queue to empty. The SDK calls it at exit, for up
  #   to `shutdown_timeout` seconds, so a short-lived process (a rake task, a
  #   script) still delivers what it captured.
  class Worker
    Job = Struct.new(:path, :body)

    MAX_BACKOFF_SECONDS = 10.0

    def initialize(configuration, transport)
      @configuration = configuration
      @transport = transport
      @mutex = Mutex.new
      @ready = ConditionVariable.new
      @idle = ConditionVariable.new
      @queue = []
      @threads = []
      @unfinished = 0
      @stopping = false
      @pid = nil
    end

    # Queue a payload for delivery.
    # @return [Boolean] false when the queue is full or the worker is closed.
    def enqueue(path, body)
      @mutex.synchronize do
        return false if @stopping

        restart_after_fork
        if @queue.size >= @configuration.background_worker_max_queue
          log("queue full (#{@queue.size}); dropped a #{path} capture")
          return false
        end
        @queue << Job.new(path, body)
        @unfinished += 1
        start_threads
        @ready.signal
      end
      true
    end

    # Wait until every queued capture has been delivered or given up on.
    # @param timeout [Numeric] seconds
    # @return [Boolean] true when the queue emptied in time.
    def flush(timeout)
      deadline = monotonic + timeout.to_f
      @mutex.synchronize do
        return true if @pid != Process.pid

        while @unfinished.positive?
          remaining = deadline - monotonic
          return false if remaining <= 0

          @idle.wait(@mutex, remaining)
        end
      end
      true
    end

    # Flush for up to `timeout` seconds, then stop the threads.
    def close(timeout)
      flush(timeout)
      threads = @mutex.synchronize do
        @stopping = true
        @ready.broadcast
        @threads.dup
      end
      threads.each { |thread| thread.join(0.1) }
      nil
    end

    private

    # Called with the mutex held. Threads and queued jobs do not survive a
    # fork, and the parent's jobs are the parent's to deliver.
    def restart_after_fork
      return if @pid == Process.pid

      @pid = Process.pid
      @queue.clear
      @threads = []
      @unfinished = 0
    end

    # Called with the mutex held.
    def start_threads
      @threads.select!(&:alive?)
      wanted = [@configuration.background_worker_threads.to_i, 1].max
      (wanted - @threads.size).times do
        thread = Thread.new { run }
        thread.name = "rewind_rewind-worker" if thread.respond_to?(:name=)
        thread.report_on_exception = false
        @threads << thread
      end
    end

    def run
      loop do
        job = @mutex.synchronize do
          @ready.wait(@mutex) while @queue.empty? && !@stopping
          return if @queue.empty?

          @queue.shift
        end
        begin
          deliver(job)
        rescue StandardError => e
          log("#{job.path} failed: #{e.class}: #{e.message}")
        ensure
          @mutex.synchronize do
            @unfinished -= 1
            @idle.broadcast if @unfinished.zero?
          end
        end
      end
    end

    def deliver(job)
      attempt = 0
      loop do
        result = @transport.post(job.path, job.body)
        return if result.success?

        attempt += 1
        if !result.retryable? || attempt > @configuration.max_retries || @stopping
          log("#{job.path} failed: #{result}")
          return
        end
        sleep(backoff(attempt, result.retry_after))
      end
    end

    def backoff(attempt, retry_after)
      [retry_after || (0.5 * (2**(attempt - 1))), MAX_BACKOFF_SECONDS].min
    end

    def log(message)
      logger = @configuration.logger
      logger.warn("[RewindRewind] #{message}") if logger.respond_to?(:warn)
    rescue StandardError
      nil
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
