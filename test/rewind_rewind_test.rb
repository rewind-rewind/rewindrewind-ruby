# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "json"
require "minitest/autorun"
require "minitest/mock"
require "socket"
require "rewind_rewind"

# These tests read what the server received right after capturing, so they
# send synchronously; BackgroundDeliveryTest covers the background worker.
ENV["REWINDREWIND_BACKGROUND_WORKER_THREADS"] = "0"

module ActionView
  class Template
    class Error < StandardError; end
  end
end

class ConnectionNotEstablished < StandardError; end

class RewindRewindTest < Minitest::Test
  def teardown
    RewindRewind.reset!
  end

  def test_feedback_uses_admin_credentials_and_production_time_defaults
    with_server(2) do |endpoint, requests|
      RewindRewind.configure do |config|
        config.endpoint = endpoint
        config.admin_key = "rr_admin"
        config.project_id = "p1"
        config.environment = "production"
      end
      identity = { output_kind: "job", output_id: "job1", identity_id: "u1" }
      assert_equal true, RewindRewind.submit_feedback(**identity, rating: "positive", provenance: { output_produced_at: 123 })["ok"]
      assert_equal "Bearer rr_admin", requests.first[:headers]["authorization"]
      assert_equal "production", requests.first[:body]["provenance"]["environment"]
      RewindRewind.current_feedback(**identity)
      assert_equal "/api/projects/p1/feedback/current?output_kind=job&output_id=job1&identity_id=u1", requests.last[:path]
    end
  end

  def test_identify_posts_a_link_without_an_event
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "rrpub_test"
        c.endpoint = endpoint
        c.environment = "test"
      end
      assert_equal true, RewindRewind.identify(email: "a@example.com", identity_id: "u1", org_id: "org1", sync: true)
      assert_equal "/v1/identify", requests[0][:path]
      assert_equal({ "email" => "a@example.com", "identityId" => "u1", "orgId" => "org1" }, requests[0][:body])
    end
  end

  # --- Backtrace / in_app detection -----------------------------------------

  def test_in_app_detection_app_vs_gem_vs_stdlib
    config = RewindRewind::Configuration.new
    config.project_root = "/srv/app"

    backtrace = [
      "/srv/app/lib/worker.rb:10:in 'Worker#run'",
      "/srv/app/vendor/bundle/ruby/3.4.0/gems/foo-1.0/lib/foo.rb:3:in 'Foo.bar'",
      "/usr/lib/ruby/3.4.0/net/http.rb:1600:in 'start'",
      "smoke.rb:5:in '<main>'"
    ]
    frames = RewindRewind::Backtrace.parse(backtrace, config)

    assert_equal true, frames[0][:in_app], "app frame should be in_app"
    assert_equal "Worker", frames[0][:module]
    assert_equal 10, frames[0][:line]
    assert_equal false, frames[1][:in_app], "vendored gem frame must not be in_app"
    assert_equal false, frames[2][:in_app], "stdlib frame must not be in_app"
  end

  def test_first_in_app_frame_resolves_culprit
    config = RewindRewind::Configuration.new
    config.project_root = "/srv/app"
    backtrace = [
      "/usr/lib/ruby/3.4.0/json.rb:1:in 'generate'",
      "/srv/app/app.rb:42:in 'render'"
    ]
    frames = RewindRewind::Backtrace.parse(backtrace, config)
    first_in_app = frames.find { |f| f[:in_app] }

    assert_equal "/srv/app/app.rb", first_in_app[:filename]
    assert_equal "render", first_in_app[:function]
  end

  def test_relative_app_path_is_in_app
    config = RewindRewind::Configuration.new
    config.project_root = Dir.pwd
    frame = RewindRewind::Backtrace.frame_for("smoke.rb:5:in '<main>'", config.project_root)

    assert_equal true, frame[:in_app]
  end

  # --- capture_exception payload --------------------------------------------

  def test_capture_exception_payload
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "rrpub_secret"
        c.endpoint = endpoint
        c.environment = "production"
        c.release = "ruby@1.2.3"
        c.tags = { service: "worker" }
        c.project_root = File.expand_path("..", __dir__)
      end

      begin
        raise "boom with a real backtrace"
      rescue StandardError => e
        assert_equal true, RewindRewind.capture_exception(
          e, extra: { queue: "critical" }, identity: { id: "u1", email: "u@x.com" }
        )
      end

      req = requests[0]
      assert_equal "/v1/exceptions", req[:path]
      assert_equal "Bearer rrpub_secret", req[:headers]["authorization"]
      assert_equal "application/json", req[:headers]["content-type"]

      body = req[:body]
      assert_equal "ruby", body["platform"]
      assert_equal "error", body["level"]
      assert_equal "production", body["environment"]
      assert_equal "boom with a real backtrace", body["message"]
      assert_equal "RuntimeError", body["exception"]["type"]
      assert_equal({ "queue" => "critical" }, body["extra"])
      assert_equal({ "service" => "worker" }, body["tags"])
      assert_equal({ "id" => "u1", "email" => "u@x.com" }, body["identity"])
      assert body["timestamp"].is_a?(Integer)

      top = body["exception"]["stacktrace"].first
      assert top["filename"].include?("rewind_rewind_test.rb")
      assert top["line"] > 0
      assert_equal true, top["in_app"]
    end
  end

  def test_capture_event_payload
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "rrpub_secret"
        c.endpoint = endpoint
        c.environment = "production"
        c.tags = { service: "worker" }
      end

      assert_equal true, RewindRewind.capture_event(
        "job.finished", properties: { duration_ms: 123 }, identity_id: "u1", source: "backend"
      )

      body = requests[0][:body]
      assert_equal "/v1/events", requests[0][:path]
      assert_equal "job.finished", body["type"]
      assert_equal "production", body["environment"]
      assert_equal "u1", body["identity_id"]
      assert_equal "backend", body["source"]
      assert_equal({ "duration_ms" => 123, "service" => "worker" }, body["properties"])
    end
  end

  # --- safety / no-op behaviour ---------------------------------------------

  def test_unconfigured_is_safe_noop
    refute RewindRewind.configured?
    assert_equal false, RewindRewind.capture_exception(RuntimeError.new("x"))
    assert_equal false, RewindRewind.capture_event("x")
  end

  def test_missing_api_key_disables_client
    RewindRewind.configure { |c| c.api_key = nil; c.environment = "production" }
    refute RewindRewind.configured?
  end

  def test_missing_environment_disables_client
    RewindRewind.configure { |c| c.api_key = "k"; c.environment = nil }
    refute RewindRewind.configured?
  end

  def test_capture_never_raises_on_transport_failure
    RewindRewind.configure do |c|
      c.api_key = "k"
      c.environment = "production"
      c.endpoint = "http://127.0.0.1:1" # nothing listening
      c.timeout = 0.2
    end
    assert_equal false, RewindRewind.capture_exception(RuntimeError.new("x"))
  end

  def test_rack_middleware_reports_and_reraises
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      app = ->(_env) { raise ArgumentError, "Bad route" }
      middleware = RewindRewind::Rack.new(app)

      assert_raises(ArgumentError) do
        middleware.call(
          "REQUEST_METHOD" => "POST", "PATH_INFO" => "/submit",
          "rack.url_scheme" => "https", "HTTP_HOST" => "example.com"
        )
      end

      body = requests[0][:body]
      assert_equal "Bad route", body["message"]
      assert_equal "POST", body["request"]["method"]
      assert_equal "/submit", body["request"]["path"]
      assert_equal "https://example.com/submit", body["request"]["url"]
    end
  end

  # --- per-exception idempotency guard (double-capture fix) -----------------

  def test_mark_reported_dedupes_same_exception_object
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      error = RuntimeError.new("boom")
      refute RewindRewind.already_reported?(error)

      # First capture goes through and marks the object.
      assert_equal true, RewindRewind.capture_exception(error)
      RewindRewind.mark_reported!(error)
      assert RewindRewind.already_reported?(error)

      # A second path that respects the guard must skip the same object.
      skip_second = RewindRewind.already_reported?(error)
      RewindRewind.capture_exception(error) unless skip_second

      assert_equal 1, requests.length, "same exception object must send exactly one payload"
    end
  end

  def test_two_different_exceptions_both_send
    with_server(2) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      [RuntimeError.new("one"), RuntimeError.new("two")].each do |error|
        next if RewindRewind.already_reported?(error)

        RewindRewind.capture_exception(error)
        RewindRewind.mark_reported!(error)
      end

      assert_equal 2, requests.length, "two distinct exception objects must each send"
    end
  end

  def test_template_error_and_its_cause_are_one_capture_when_middleware_reports_first
    captured = []
    RewindRewind.stub(:capture_exception, ->(error, **) { captured << error; true }) do
      middleware = RewindRewind::Rack.new(->(_env) { render_template_with_lost_connection })
      wrapper = assert_raises(ActionView::Template::Error) { middleware.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/") }

      assert RewindRewind.already_reported?(wrapper.cause),
             "Rails reports the unwrapped cause next; it must be recognised as reported"
    end

    assert_equal [ConnectionNotEstablished], captured.map(&:class)
  end

  def test_template_error_is_skipped_when_its_cause_was_reported_first
    wrapper = begin
      render_template_with_lost_connection
    rescue ActionView::Template::Error => e
      e
    end
    RewindRewind.mark_reported!(wrapper.cause)

    captured = []
    RewindRewind.stub(:capture_exception, ->(error, **) { captured << error; true }) do
      middleware = RewindRewind::Rack.new(->(_env) { raise wrapper })
      assert_raises(ActionView::Template::Error) { middleware.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/") }
    end

    assert_empty captured
  end

  def test_truncated_backtrace_keeps_the_innermost_app_frame
    config = RewindRewind::Configuration.new
    config.project_root = "/srv/app"
    gems = "/srv/app/.gems/ruby/3.4.0/gems"
    backtrace = Array.new(70) { |i| "#{gems}/activerecord-8.1.4.1/lib/active_record/frame_#{i}.rb:#{i + 1}:in 'Frame#call'" }
    backtrace.insert(64, "/srv/app/app/controllers/pages_controller.rb:12:in 'PagesController#show'")

    frames = RewindRewind::Backtrace.parse(backtrace, config, limit: 50)

    assert_equal 50, frames.length
    assert_equal "#{gems}/activerecord-8.1.4.1/lib/active_record/frame_0.rb", frames.first[:filename]
    app_frame = frames.find { |frame| frame[:in_app] }
    refute_nil app_frame, "the app frame beyond the innermost 50 must survive truncation"
    assert_equal "PagesController#show", app_frame[:function]
  end

  def test_short_backtrace_is_unchanged_by_truncation
    config = RewindRewind::Configuration.new
    config.project_root = "/srv/app"
    backtrace = ["/srv/app/app.rb:1:in 'a'", "/usr/lib/ruby/3.4.0/json.rb:2:in 'b'"]

    assert_equal %w[a b], RewindRewind::Backtrace.parse(backtrace, config, limit: 50).map { |frame| frame[:function] }
  end

  def test_guard_helpers_never_raise_on_frozen_or_odd_objects
    frozen = RuntimeError.new("frozen").freeze
    # Must not raise even when the object rejects ivar mutation.
    assert_nil RewindRewind.mark_reported!(frozen)
    assert_equal false, RewindRewind.already_reported?(frozen),
                 "frozen object could not be marked, so reports as not-reported"

    # Defensive against non-exception / odd inputs.
    assert_nil RewindRewind.mark_reported!(nil)
    assert_equal false, RewindRewind.already_reported?(nil)
  end

  # --- query-string stripping (fix 2) ---------------------------------------

  def test_rack_drops_query_string_from_request_context
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      app = ->(_env) { raise ArgumentError, "Bad route" }
      middleware = RewindRewind::Rack.new(app)

      assert_raises(ArgumentError) do
        middleware.call(
          "REQUEST_METHOD" => "GET", "PATH_INFO" => "/reset",
          "QUERY_STRING" => "reset_token=supersecret&foo=bar",
          "rack.url_scheme" => "https", "HTTP_HOST" => "example.com"
        )
      end

      request = requests[0][:body]["request"]
      assert_equal "/reset", request["path"]
      assert_equal "https://example.com/reset", request["url"]
      refute_includes request["url"], "supersecret"
      refute_includes request["url"], "?"
      refute request.key?("query_string"), "query_string must not be captured"
    end
  end

  # --- sensitive-data scrubbing (fix 1) -------------------------------------

  def test_scrubs_sensitive_keys_in_extra_tags_user_request
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      RewindRewind.capture_exception(
        RuntimeError.new("x"),
        extra: {
          password: "hunter2",
          api_key: "rrpub_leak",
          nested: { authorization: "Bearer abc", note: "keep" },
          items: [{ credit_card: "4111", label: "ok" }]
        },
        tags: { secret_token: "t", region: "us-east" },
        identity: { id: "u1", email: "u@x.com", session: "sess-123" },
        request: { method: "GET", path: "/x", cookie: "sid=abc" }
      )

      body = requests[0][:body]
      assert_equal "[FILTERED]", body["extra"]["password"]
      assert_equal "[FILTERED]", body["extra"]["api_key"]
      assert_equal "[FILTERED]", body["extra"]["nested"]["authorization"]
      assert_equal "keep", body["extra"]["nested"]["note"]
      assert_equal "[FILTERED]", body["extra"]["items"][0]["credit_card"]
      assert_equal "ok", body["extra"]["items"][0]["label"]
      assert_equal "[FILTERED]", body["tags"]["secret_token"]
      assert_equal "us-east", body["tags"]["region"]
      # identity[:id]/email are intentional attribution and must survive.
      assert_equal "u1", body["identity"]["id"]
      assert_equal "u@x.com", body["identity"]["email"]
      assert_equal "[FILTERED]", body["identity"]["session"]
      assert_equal "[FILTERED]", body["request"]["cookie"]
      assert_equal "/x", body["request"]["path"]
    end
  end

  def test_scrubs_sensitive_keys_in_event_properties
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      RewindRewind.capture_event(
        "signup", properties: { plan: "pro", access_key: "AKIA", cvv: "123" }
      )

      props = requests[0][:body]["properties"]
      assert_equal "pro", props["plan"]
      assert_equal "[FILTERED]", props["access_key"]
      assert_equal "[FILTERED]", props["cvv"]
    end
  end

  def test_sensitive_fields_is_configurable_and_disableable
    with_server(2) do |endpoint, requests|
      # Custom regexp extends the denylist.
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.sensitive_fields = /custom_field/i
      end
      RewindRewind.capture_event("e", properties: { custom_field: "x", password: "p" })
      props = requests[0][:body]["properties"]
      assert_equal "[FILTERED]", props["custom_field"]
      assert_equal "p", props["password"], "non-matching key passes when overridden"

      # nil disables scrubbing entirely.
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.sensitive_fields = nil
      end
      RewindRewind.capture_event("e", properties: { password: "p" })
      assert_equal "p", requests[1][:body]["properties"]["password"]
    end
  end

  # --- excluded exceptions (default denylist) -------------------------------

  # Stub the framework class names the default denylist matches, without
  # pulling in Rails/Rack. Defining them as real constants lets us raise/rescue
  # actual instances and exercise the ancestry walk.
  module ActionController
    class BadRequest < StandardError; end
  end
  class SubclassOfBadRequest < ActionController::BadRequest; end

  def test_excluded_exception_is_not_sent
    with_server(0) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.excluded_exceptions = ["RewindRewindTest::ActionController::BadRequest"]
      end

      error = ActionController::BadRequest.new("Invalid request parameters")
      assert_equal false, RewindRewind.capture_exception(error),
                   "excluded exception must be dropped (returns false)"
      assert_equal 0, requests.length, "excluded exception must send zero payloads"
    end
  end

  def test_nothing_excluded_by_default
    # Boundary: the SDK never silently drops a potentially-actionable exception.
    # The default list is empty; the framework-4xx denylist is opt-in.
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
      end

      assert_empty RewindRewind::Configuration::DEFAULT_EXCLUDED_EXCEPTIONS
      assert_equal true, RewindRewind.capture_exception(
        ActionController::BadRequest.new("captured by default, not silently dropped")
      )
      assert_equal 1, requests.length
    end
  end

  def test_suggested_denylist_excludes_when_opted_in
    with_server(0) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        # Opt into the suggested template, plus point a stub at it so the
        # name-based match fires against our local ActionController::BadRequest.
        c.excluded_exceptions =
          RewindRewind::Configuration::SUGGESTED_EXCLUDED_EXCEPTIONS +
          ["RewindRewindTest::ActionController::BadRequest"]
      end

      assert_equal false, RewindRewind.capture_exception(
        ActionController::BadRequest.new("Rack::Multipart::EmptyContentError")
      )
      assert_equal 0, requests.length
    end
  end

  def test_subclass_of_excluded_is_excluded
    with_server(0) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.excluded_exceptions = ["RewindRewindTest::ActionController::BadRequest"]
      end

      assert_equal false, RewindRewind.capture_exception(
        SubclassOfBadRequest.new("subclass should be excluded too")
      )
      assert_equal 0, requests.length
    end
  end

  def test_excluded_via_cause_chain
    with_server(0) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.excluded_exceptions = ["RewindRewindTest::ActionController::BadRequest"]
      end

      wrapped =
        begin
          begin
            raise ActionController::BadRequest, "root multipart error"
          rescue ActionController::BadRequest
            raise RuntimeError, "wrapper around an excluded cause"
          end
        rescue RuntimeError => e
          e
        end

      assert_equal false, RewindRewind.capture_exception(wrapped),
                   "exception whose cause is excluded must also be dropped"
      assert_equal 0, requests.length
    end
  end

  def test_normal_exception_is_sent
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.excluded_exceptions = ["RewindRewindTest::ActionController::BadRequest"]
      end

      assert_equal true, RewindRewind.capture_exception(RuntimeError.new("real bug")),
                   "non-excluded exception must still be sent"
      assert_equal 1, requests.length
      assert_equal "real bug", requests[0][:body]["message"]
    end
  end

  def test_host_customized_excluded_list_is_honored
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        # Host replaces the default list with a single custom entry.
        c.excluded_exceptions = ["ArgumentError"]
      end

      # ArgumentError is now excluded...
      assert_equal false, RewindRewind.capture_exception(ArgumentError.new("noise"))
      # ...but a default-list class is no longer excluded (list was replaced).
      assert_equal true, RewindRewind.capture_exception(
        ActionController::BadRequest.new("now sent because list was replaced")
      )
      assert_equal 1, requests.length
    end
  end

  def test_empty_excluded_list_disables_exclusion
    with_server(1) do |endpoint, requests|
      RewindRewind.configure do |c|
        c.api_key = "k"
        c.endpoint = endpoint
        c.environment = "production"
        c.excluded_exceptions = []
      end

      assert_equal true, RewindRewind.capture_exception(
        ActionController::BadRequest.new("not excluded when list is empty")
      )
      assert_equal 1, requests.length
    end
  end

  # --- endpoint validation (fix 3) ------------------------------------------

  def test_endpoint_allows_https_and_localhost_http
    %w[
      https://rewindrewind.com
      https://ingest.example.com/v1
      http://localhost:3000
      http://127.0.0.1:9292
      http://[::1]:8080
    ].each do |url|
      config = RewindRewind::Configuration.new
      config.endpoint = url
      assert_equal url, config.endpoint
    end
  end

  def test_endpoint_rejects_cleartext_remote_and_bad_schemes
    config = RewindRewind::Configuration.new
    assert_raises(ArgumentError) { config.endpoint = "http://evil.example.com" }
    assert_raises(ArgumentError) { config.endpoint = "ftp://rewindrewind.com" }
    assert_raises(ArgumentError) { config.endpoint = "rewindrewind.com" }
  end

  private

  def render_template_with_lost_connection
    raise ConnectionNotEstablished, "Connection refused"
  rescue ConnectionNotEstablished => e
    raise ActionView::Template::Error, e.message
  end

  def with_server(expected_requests)
    server = TCPServer.new("127.0.0.1", 0)
    requests = []
    endpoint = "http://127.0.0.1:#{server.addr[1]}"
    thread = Thread.new do
      expected_requests.times do
        socket = server.accept
        begin
          request_line = socket.gets
          _method, path, = request_line.split(" ")
          headers = read_headers(socket)
          body = socket.read(headers.fetch("content-length", "0").to_i)
          requests << { path: path, headers: headers, body: body.empty? ? nil : JSON.parse(body) }
          socket.write("HTTP/1.1 202 Accepted\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}")
        ensure
          socket.close
        end
      end
    end

    yield endpoint, requests
  ensure
    thread.join if thread
    server.close if server
  end

  def read_headers(socket)
    headers = {}
    while (line = socket.gets)
      stripped = line.strip
      break if stripped.empty?

      key, value = stripped.split(":", 2)
      headers[key.downcase] = value.strip
    end
    headers
  end
end

class BackgroundDeliveryTest < Minitest::Test
  UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  def teardown
    RewindRewind.reset!
  end

  # A server that answers each request with the next status in `statuses`
  # (202 once they run out) after `delay` seconds, and keeps connections open.
  class FakeServer
    attr_reader :requests, :connections, :endpoint

    def initialize(statuses: [], delay: 0)
      @statuses = statuses.dup
      @delay = delay
      @requests = Queue.new
      @connections = 0
      @server = TCPServer.new("127.0.0.1", 0)
      @endpoint = "http://127.0.0.1:#{@server.addr[1]}"
      @thread = Thread.new { loop { serve(@server.accept) } }
    end

    def close
      @thread.kill
      @server.close
    end

    def take(count, timeout: 5)
      Array.new(count) { @requests.pop(timeout: timeout) }
    end

    private

    def serve(socket)
      @connections += 1
      Thread.new do
        while (line = socket.gets)
          _method, path, = line.split(" ")
          headers = {}
          while (header = socket.gets) && !header.strip.empty?
            key, value = header.strip.split(":", 2)
            headers[key.downcase] = value.strip
          end
          body = JSON.parse(socket.read(headers.fetch("content-length", "0").to_i))
          sleep(@delay) if @delay.positive?
          status = @statuses.shift || 202
          @requests << { path: path, body: body, status: status }
          socket.write("HTTP/1.1 #{status} X\r\nContent-Length: 2\r\nRetry-After: 0.05\r\n\r\n{}")
        end
      rescue IOError, SystemCallError
        nil
      ensure
        socket.close
      end
    end
  end

  def configure(server, **settings)
    RewindRewind.configure do |c|
      c.api_key = "rrpub_k"
      c.endpoint = server.endpoint
      c.environment = "production"
      c.background_worker_threads = 1
      settings.each { |key, value| c.public_send("#{key}=", value) }
    end
  end

  def test_capture_returns_before_the_server_answers
    server = FakeServer.new(delay: 0.5)
    configure(server)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal true, RewindRewind.capture_event("signup")
    assert_equal true, RewindRewind.capture_exception(RuntimeError.new("boom"))
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.2

    assert RewindRewind.flush(5)
    event, exception = server.take(2)
    assert_equal "/v1/events", event[:path]
    assert_match UUID, event[:body]["event_id"]
    assert_equal "/v1/exceptions", exception[:path]
    assert_match UUID, exception[:body]["event_id"]
    refute_equal event[:body]["event_id"], exception[:body]["event_id"]
  ensure
    server&.close
  end

  def test_retries_with_the_same_event_id
    server = FakeServer.new(statuses: [503, 429])
    configure(server)
    RewindRewind.capture_event("signup")
    assert RewindRewind.flush(5)
    attempts = server.take(3)
    assert_equal [503, 429, 202], attempts.map { |attempt| attempt[:status] }
    assert_equal 1, attempts.map { |attempt| attempt[:body]["event_id"] }.uniq.size
  ensure
    server&.close
  end

  def test_gives_up_after_max_retries_and_on_a_client_error
    server = FakeServer.new(statuses: [500, 500, 400])
    configure(server, max_retries: 1)
    RewindRewind.capture_event("a")
    RewindRewind.capture_event("b")
    assert RewindRewind.flush(5)
    assert_equal [500, 500, 400], server.take(3).map { |attempt| attempt[:status] }
    assert_empty server.requests
  ensure
    server&.close
  end

  def test_keeps_one_connection_for_many_captures
    server = FakeServer.new
    configure(server)
    5.times { |i| RewindRewind.capture_event("e#{i}") }
    assert RewindRewind.flush(5)
    assert_equal 5, server.take(5).size
    assert_equal 1, server.connections
  ensure
    server&.close
  end

  def test_drops_a_capture_when_the_queue_is_full
    server = FakeServer.new(delay: 0.3)
    configure(server, background_worker_max_queue: 1)
    results = Array.new(4) { RewindRewind.capture_event("burst") }
    assert_equal true, results.first
    assert_includes results, false
    assert RewindRewind.flush(5)
  ensure
    server&.close
  end

  def test_sync_reports_the_outcome
    server = FakeServer.new(statuses: [202, 400])
    configure(server)
    assert_equal true, RewindRewind.capture_event("job.delivered", sync: true)
    assert_equal false, RewindRewind.capture_event("job.delivered", sync: true)
    assert_equal 2, server.take(2).size
  ensure
    server&.close
  end

  def test_event_id_is_kept_or_hashed_to_a_stable_uuid
    server = FakeServer.new
    configure(server)
    given = "0F8FAD5B-D9CB-469F-A165-70867728950E"
    RewindRewind.capture_event("a", event_id: given, sync: true)
    RewindRewind.capture_event("b", event_id: 42, sync: true)
    RewindRewind.capture_event("c", event_id: "42", sync: true)
    ids = server.take(3).map { |request| request[:body]["event_id"] }
    assert_equal given.downcase, ids[0]
    assert_match UUID, ids[1]
    assert_equal ids[1], ids[2]
  ensure
    server&.close
  end

  def test_a_forked_child_starts_its_own_worker
    skip "fork is not available" unless Process.respond_to?(:fork)

    server = FakeServer.new
    configure(server)
    RewindRewind.capture_event("parent")
    assert RewindRewind.flush(5)
    pid = fork do
      RewindRewind.capture_event("child")
      exit!(RewindRewind.flush(5) ? 0 : 1)
    end
    Process.wait(pid)
    assert_equal 0, $?.exitstatus
    assert_equal %w[parent child], server.take(2).map { |request| request[:body]["type"] }
  ensure
    server&.close
  end

  def test_threads_zero_sends_synchronously
    server = FakeServer.new
    configure(server, background_worker_threads: 0)
    assert_equal true, RewindRewind.capture_event("inline")
    assert_equal 1, server.requests.size
  ensure
    server&.close
  end
end
