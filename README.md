# RewindRewind Ruby SDK

The official Ruby client for [RewindRewind](https://rewindrewind.com) — exception
tracking and product events. It has a **framework-agnostic core** that works in
any plain Ruby program (no Rails required, zero runtime gem dependencies) and a
**separate, optional Rails integration** that loads automatically only when Rails
is present.

## Installation

Install from the RewindRewind gem index (no public RubyGems account needed):

```ruby
# Gemfile
source "https://rewindrewind.com/gems" do
  gem "rewind_rewind"
end
```

```sh
bundle install
```

Or without Bundler:

```sh
gem install rewind_rewind --source https://rewindrewind.com/gems
```

The SDK uses only the Ruby standard library (`net/http`, `json`, `uri`).

## Quick start (plain Ruby)

```ruby
require "rewind_rewind"

RewindRewind.configure do |config|
  config.api_key     = ENV["REWINDREWIND_PROJECT_KEY"] # rrpub_...
  config.environment = "production"                    # REQUIRED, <= 64 chars
  config.release     = ENV["GIT_SHA"]                  # optional
  config.tags        = { service: "ingest-worker" }    # merged into every payload
end

begin
  risky_operation!
rescue => e
  RewindRewind.capture_exception(e, tags: { queue: "critical" })
  raise
end
```

Everything you can set:

| Setting        | Default                                   | Notes |
|----------------|-------------------------------------------|-------|
| `api_key`      | `ENV["REWINDREWIND_PROJECT_KEY"]`         | `Authorization: Bearer <key>` |
| `endpoint`     | `ENV["REWINDREWIND_ENDPOINT"]` or `https://rewindrewind.com` | trailing slash stripped |
| `environment`  | `ENV["REWINDREWIND_ENVIRONMENT"]` / `RACK_ENV` / `RAILS_ENV` | **required**, truncated to 64 chars |
| `release`      | `ENV["REWINDREWIND_RELEASE"]`             | |
| `tags`         | `{}`                                      | merged into every capture |
| `timeout`      | `ENV["REWINDREWIND_TIMEOUT"]` or `5.0` seconds | open/read/write timeout for one request, on the worker thread |
| `background_worker_threads` | `ENV["REWINDREWIND_BACKGROUND_WORKER_THREADS"]` or `1` | `0` sends each capture on the calling thread |
| `background_worker_max_queue` | `100`                        | a capture made while the queue is full is dropped |
| `shutdown_timeout` | `2.0` seconds                         | how long the process waits at exit to deliver queued captures |
| `max_retries`  | `2`                                       | extra background attempts after no answer, a 429, or a 5xx |
| `enabled`      | `true`                                    | master kill switch |
| `logger`       | `nil`                                     | gets `warn` on swallowed transport errors |
| `project_root` | Bundler root / cwd                        | drives `in_app` frame detection |

If `api_key` or `environment` is missing, or `enabled` is false, the client is
**not** built and all capture calls become safe no-ops returning `false`.

## Capturing exceptions

```ruby
RewindRewind.capture_exception(
  error,
  level:       "error",            # or "warning", "info"
  fingerprint: ["billing", "v2"],  # optional dedupe override
  tags:        { tenant: "acme" }, # merged over configured tags
  extra:       { invoice_id: 42 }, # arbitrary structured context
  identity:    { id: "u_1", email: "a@b.com" },
  request:     { method: "POST", path: "/charge" }
)
```

Captures **never raise** into your code. Transport failures are swallowed (and
logged via `config.logger` if set), and the call returns `true`/`false`.

## Delivery

Captures are sent by a background thread, so the code that captures never
waits on the network. This is the same model as sentry-ruby, and it needs no
job processor:

- A capture returns `true` as soon as it is queued. The queue holds
  `background_worker_max_queue` captures; when it is full, a capture is dropped
  (and logged) rather than blocking your code.
- The worker keeps one keep-alive connection, and retries a delivery that got
  no answer, a 429, or a 5xx, up to `max_retries` times with backoff.
- It starts on the first capture and starts again after a fork, so each Puma or
  Unicorn worker process sends its own captures.
- At exit, the process waits up to `shutdown_timeout` seconds for the queue to
  empty. Call `RewindRewind.flush` to wait at another point (for example, at
  the end of a short script).

Every capture carries an `event_id`, and RewindRewind stores one copy per id.
A retry, from the worker or from your own code, is therefore never stored twice.

### When you need the outcome

Pass `sync: true` to send on the calling thread and get back whether the server
accepted the capture. Pass a stable `event_id:` (the id of the record you are
delivering; a non-UUID value is hashed to a UUID) so a job can retry freely:

```ruby
class DeliverAppEventJob < ApplicationJob
  retry_on DeliveryError, attempts: 5

  def perform(app_event)
    delivered = RewindRewind.capture_event(
      app_event.name,
      properties: app_event.properties,
      event_id:   app_event.id,
      sync:       true
    )
    raise DeliveryError, "RewindRewind rejected AppEvent #{app_event.id}" unless delivered
  end
end
```

Set `background_worker_threads = 0` to make every capture synchronous (for
example in tests).

## Capturing events

```ruby
RewindRewind.capture_event(
  "checkout.completed",
  properties:   { amount_cents: 4200, currency: "usd" },
  identity_id:  "user_1",
  anonymous_id: "anon_abc",
  source:       "backend"
)
```

## Rack apps (Sinatra, Roda, bare Rack, …)

The middleware is pure Rack — no Rails involved:

```ruby
# config.ru
require "rewind_rewind"

RewindRewind.configure do |c|
  c.api_key     = ENV["REWINDREWIND_PROJECT_KEY"]
  c.environment = ENV["RACK_ENV"] || "production"
end

use RewindRewind::Rack
run MyApp
```

It reports unhandled exceptions (with request method/path/url/IP/user-agent
context) and then re-raises so your own error handling is untouched.

## Rails

Just add the gem. The bundled Railtie loads **only when Rails is defined** and:

- defaults `environment` to `Rails.env` and `project_root` to `Rails.root`,
- routes `config.logger` to `Rails.logger`,
- inserts `RewindRewind::Rack` into the middleware stack,
- subscribes to the Rails error reporter (`Rails.error`) so handled errors flow
  through too.

Set your key (and any tags/release) in an initializer:

```ruby
# config/initializers/rewind_rewind.rb
RewindRewind.configure do |c|
  c.api_key = Rails.application.credentials.rewind_rewind_key
  c.release = ENV["GIT_SHA"]
  c.tags    = { app: "store" }
end
```

## How `in_app` frame detection works

RewindRewind derives an issue's **culprit** from the first `in_app: true` stack
frame. When no frame is in-app, the issue groups by exception type and message
alone. The SDK sends at most 50 frames; when a deep stack puts the first in-app
frame past that limit, it keeps the frames around it. The SDK therefore flags a frame as
in-app only when its file path lives **under the configured `project_root`** and
is **not** inside a gems / Ruby stdlib / `vendor/bundle` / version-manager path.
This keeps culprits pointing at your application code instead of `net/http` or a
dependency. Override detection by setting `config.project_root` to one or more
absolute paths.

## License

MIT

## Process feedback

With core gem 1.5 or later, set `REWINDREWIND_API_KEY` and `REWINDREWIND_PROJECT_ID` on the server, or set `config.admin_key` and `config.project_id`.

```ruby
identity = { output_kind: "sprite_sheet", output_id: job.id.to_s, identity_id: user.id.to_s }
receipt = RewindRewind.submit_feedback(**identity, rating: "positive",
  provenance: { output_produced_at: job.completed_at.iso8601 },
  expected_revision: 0, idempotency_key: "#{job.id}:#{user.id}:1")
current = RewindRewind.current_feedback(**identity)
```

Wait for the receipt before confirming a save. After a transport error, retry the same payload with the same idempotency key. Use `output_id:identity_id:revision` for each intended change. On a revision conflict, read the current answer before amending.
