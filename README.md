# Monitorex

[![CI](https://github.com/GustavoZiaugra/monitorex/actions/workflows/ci.yml/badge.svg)](https://github.com/GustavoZiaugra/monitorex/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/monitorex)](https://hex.pm/packages/monitorex)
[![Hex Docs](https://img.shields.io/badge/docs-hexpm-blue)](https://hexdocs.pm/monitorex)
[![Downloads](https://img.shields.io/hexpm/dt/monitorex)](https://hex.pm/packages/monitorex)
[![License](https://img.shields.io/hexpm/l/monitorex)](https://github.com/GustavoZiaugra/monitorex/blob/main/LICENSE.md)

**Real-time HTTP telemetry dashboard for Elixir/Phoenix applications.**

Monitorex monitors outbound (Tesla, Finch/Req) and inbound (Phoenix) HTTP traffic, aggregates it into ETS-backed metrics, and renders a live-updating dark-theme dashboard — no database required.

![Outbound Overview](assets/screenshots/outbound-overview.png)

## Features

- **Outbound monitoring** — track HTTP requests from Tesla, Finch, or Req
- **Inbound monitoring** — track Phoenix router dispatch with per-consumer breakdowns
- **Mount anywhere** — works at any path prefix (e.g. `/monitoring`); nav links, assets, exports and the LiveView socket are prefix-aware
- **One-command install** — `mix igniter.install monitorex` sets up the dependency, router mount, source detection and Tesla-on-Finch dedup
- **Live dashboard** — 8 pages: Overview, Outbound/Inbound, host/route detail, timeline, consumer analytics
- **Timeline inspector** — split-pane page with event list + request/response detail viewer
- **Auto-refresh** — LiveView updates every 2 seconds
- **Sort, filter, paginate** — interactive data tables on every page
- **Responsive** — works on desktop and mobile (collapsible sidebar, card-layout tables)
- **Dark theme** — polished design system with SVG icons and custom properties
- **Cluster support** — aggregate data across multiple BEAM nodes
- **Health check** — `GET /monitorex/health`, below the mount path, with Collector status, queue depths, ETS sizes
- **Prometheus metrics** — `GET /monitorex/metrics`, below the mount path, for requests, errors, latency, ETS sizes ([access](#prometheus-metrics))
- **Alert webhooks** — configurable thresholds (error rate, latency, request rate, host down) with debounced dispatch
- **CSV/JSON export** — download any dashboard view, with its filters, as `.csv` or `.json`
- **REST API** — programmatic access to hosts, routes, events, and metrics via JSON endpoints
- **Slow request tracing** — separate history of requests exceeding a latency threshold, with the request/response bodies of outbound ones
- **Alert Center** — live alerts page with firing status, history, acknowledge, and snooze controls
- **Alert History** — GenServer-backed ETS storage for alert records with lifecycle management
- **Native notifications** — Slack, Discord, webhook, and Email notifiers with debounced dispatch
- **Persistent storage** — optional SQLite backend via swappable `Storage.Backend` behaviour (ETS remains default)
- **No database required** — all data lives in ETS tables (in-memory) by default

## Screenshots

| Outbound Overview | Host Detail | Timeline Inspector |
|:---:|:---:|:---:|
| ![Overview](assets/screenshots/outbound-overview.png) | ![Host Detail](assets/screenshots/host-detail.png) | ![Timeline](assets/screenshots/timeline.png) |

## Installation

### Installer (recommended)

The fastest way to add Monitorex is with [Igniter](https://hex.pm/packages/igniter), the
standard installer framework for Elixir. It inspects your application and configures
Monitorex automatically, showing a diff before writing anything:

```bash
# install igniter if you don't have it yet
mix archive.install hex igniter_new

# install and configure monitorex
mix igniter.install monitorex
```

The installer detects from your application's AST:

| Decision | Detection |
|---|---|
| Which sources to enable | which of `:tesla` / `:finch` are in your dep tree; `:req` maps to `:finch` because Req runs on Finch (`:phoenix` is always enabled) |
| Whether dedup is needed | `config :tesla, adapter: {Tesla.Adapter.Finch, _}` present → sets `clients: [:tesla, :finch]` |
| REST API handling | the built-in API is disabled (`http_dashboard api_path: false`) so it never collides with an existing `scope "/api"` |
| Where to mount | `--path` option, default `/monitoring` (warns if it collides with an existing scope) |

It writes the `config :monitorex, :sources` config, adds `import Monitorex.Router` plus a
`scope` + `pipe_through :monitoring` mount in your router, and maps Req applications to the
`:finch` source. The mount uses a dedicated `:monitoring` pipeline, so it does not depend on the
plugs of your `:browser` pipeline (see the installation guide). The manual steps below remain fully supported — the installer automates them, it does not replace them.

### Manual installation

Add `monitorex` to your `mix.exs`:

```elixir
def deps do
  [
    {:monitorex, "~> 0.9.4"}
  ]
end
```

Then run:

```bash
mix deps.get
```

## Quick Start

> **For a real Phoenix app, read the [Installation Guide](guides/getting_started.md) first.** The steps below include the essentials that the happy path leaves out (REST API security, pipeline requirements, Tesla-on-Finch dedup).

### 1. Configure sources and deduplication

In `config/config.exs`:

```elixir
# Only attach the sources you use. :phoenix monitors inbound; the rest are outbound.
# Req runs on Finch, so :finch also captures Req traffic.
config :monitorex, :sources, [:tesla, :finch, :phoenix]

# REQUIRED if Tesla runs on the Finch adapter (very common): both libraries
# emit telemetry for the same request, so without this every outbound request
# is counted twice.
config :monitorex, :clients, [:tesla, :finch]
```

### 2. Mount the dashboard in your router

The dashboard scope needs a pipeline that fetches the session, **without** your
app's CSP plug (Monitorex scripts carry no nonce). The dashboard adds CSRF
protection to its own pages, so the pipeline works with and without
`protect_from_forgery`. Mount on a dedicated host or a path prefix:

```elixir
# lib/my_app_web/router.ex
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import Monitorex.Router

  # Dashboard pipeline — mirrors :browser minus CSP.
  pipeline :monitoring do
    plug :accepts, ["html", "json"]
    plug :fetch_session
    plug :fetch_live_flash
  end

  scope "/", host: "monitoring." do
    pipe_through :monitoring
    # api_path: false — the REST API is unauthenticated and defaults to /api.
    # This also disables the Prometheus metrics, see "Prometheus metrics" below.
    http_dashboard api_path: false
  end
end
```

Point a `monitoring.` subdomain at your app, or use a path prefix (`scope "/monitoring"`).

### 3. Start your server

```bash
mix phx.server
```

Visit your dashboard (e.g. `http://monitoring.localhost:4000` or `/monitoring`) to see it.

### Mounting under a path prefix

The dashboard is fully mountable under a path prefix. Asset links and
navigation links are derived from the mount point, so a `scope "/monitoring"`
(or mounting the endpoint behind a reverse proxy) works out of the box.

The LiveView client connects to your app's LiveView socket endpoint. By
default it uses `/live`; pass `:socket_path` if your app mounts
`Phoenix.LiveView.Socket` elsewhere:

```elixir
scope "/monitoring" do
  pipe_through :browser
  http_dashboard socket_path: "/live"
end
```

The LiveView socket needs the session of your app. In your endpoint, pass the
options of `Plug.Session` to it, as a generated Phoenix application does:
`socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]`.

## Configuration

### Sources

```elixir
config :monitorex, :sources, [:tesla, :finch, :phoenix]
```

Available sources: `:tesla`, `:finch`, `:req`, `:phoenix`. Only attach the sources you use.

> **ℹ️ Req users: use the `:finch` source.** Req runs on Finch, so `:finch` captures Req traffic with full request/response details. The legacy `:req` source requires the third-party `req_telemetry` package, which pins Req 0.5 (the line affected by CVE-2026-49755); prefer `:finch` for Req 0.6+.
>
> Async Req streams (`into: :self`) are captured on HTTP/1 pools. Finch does not emit a request-level event for HTTP/2 async requests, so those remain outside the dashboard. A `Finch.stream/5` call on an HTTP/2 pool is recorded without a status, unless its accumulator is a map with a `:status`.

### Inbound path filtering

Only track requests under specific path prefixes:

```elixir
config :monitorex, :inbound_path_prefixes, ["/api", "/graphql"]
```

When not configured, all paths are tracked.

### Authentication & Access Control

Implement the `Monitorex.Resolver` behaviour to control dashboard access:

```elixir
defmodule MyApp.MonitorexResolver do
  @behaviour Monitorex.Resolver

  @impl true
  def resolve_user(conn) do
    # Return a small map with user info from your session/auth system
    case Plug.Conn.get_session(conn, :current_user) do
      nil -> %{id: nil, name: "guest"}
      user -> %{id: user.id, name: user.name}
    end
  end

  @impl true
  def resolve_access(%{id: nil}) do
    # Redirect unauthenticated users to login
    {:forbidden, "/login"}
  end

  def resolve_access(_user) do
    :all
  end
end
```

Configure it:

```elixir
config :monitorex, :resolver, MyApp.MonitorexResolver
```

If no resolver is configured, a default resolver grants full access (`:all`).

`resolve_access/1` returns one of:

- `:all` — full access
- `:read_only` — every page and the exports, but no acknowledging or snoozing of alerts
- `{:forbidden, path}` — redirect to `path`

The resolver protects the dashboard pages and the CSV/JSON exports. It does **not** protect the
[REST API](#rest-api), the [metrics](#prometheus-metrics) and the health check, which only run through the pipeline of the scope. An
`:on_mount` hook of your own protects the pages but not the exports, so also configure a resolver or
use a plug in the pipeline.

`resolve_user/1` runs when a page is requested. A page that is already open keeps its user until it
is loaded again. `resolve_access/1` runs again with each update of the page, every 2 seconds, so look
up the current state of the user there if a logout must take effect sooner.

### Consumer Identification

Monitorex identifies inbound consumers by priority:

1. **Custom function** — your own `consumer_fn`:
   ```elixir
   config :monitorex, :consumer_fn, &MyApp.extract_consumer/1
   ```
2. **Basic-auth username** — decoded from `Authorization: Basic ...`
3. **API key header** — value of `X-Api-Key` (first 8 characters)

### Deduplication

> **⚠️ Required if Tesla runs on the Finch adapter.** Tesla's Finch adapter emits both `:tesla` and `:finch` telemetry events for the same request. Without dedup, every outbound request is counted twice.

Enable dedup by listing both clients:

```elixir
config :monitorex, :clients, [:tesla, :finch]
```

The `:finch` event is the one that is kept, because it has the complete URL and headers. If a
middleware of Tesla retries or follows a redirect, each request that is sent counts. Streamed
responses (`response: :stream`) are kept as a `:tesla` event. The request must run
`Tesla.Middleware.Telemetry`.

### Endpoint Grouping

Outbound requests are counted per host and path, with IDs and tokens in the path replaced:
`/users/1` and `/users/2` are both `/users/:id`. See `Monitorex.UrlNormalizer`.

```elixir
# Your own patterns for a path segment, checked first. From OTP 28 on, a regex needs
# the E modifier to be in the configuration of a release. Remove the E for older versions.
config :monitorex, :url_normalizer_patterns, [{~r/\A[A-Z]{2}\d{4}\z/E, ":product_code"}]

# Further paths of a host are counted together as "/:other" (default: 200, 0 for no limit)
config :monitorex, :max_endpoints_per_host, 200
```

### Request/Response Detail Capture

Monitorex can capture HTTP headers and bodies for detailed inspection.

**URL redaction**

User names and passwords in URLs (`https://user:password@host`) are removed before storage. The
values of query parameters with sensitive names are replaced, whether the name is in upper or lower
case. This applies to outbound URLs, to URLs in headers such as `location` and `referer`, and to URLs
quoted in error messages. A password with a raw `/`, `?` or `#` must be percent-encoded, or the rest
of it looks like a path. Your own list replaces the default one:

```elixir
# The default
config :monitorex, :sensitive_query_params,
  ~w(key token api_key apikey secret password auth access_token refresh_token)
```

**Header redaction**

Sensitive header values are automatically redacted before storage:

```elixir
config :monitorex, :redacted_headers, [
  "authorization",
  "cookie",
  "set-cookie",
  "x-api-key",
  "x-auth-token"
]
```

**Body storage**

Body capture is disabled by default to limit memory usage. Without it, the timeline detail pane shows headers but **empty bodies** — enable it to see request/response bodies:

```elixir
# Store request and/or response bodies on the Event struct
config :monitorex, :store_request_body, true
config :monitorex, :store_response_body, true

# Truncate bodies larger than N bytes (default: 10_000)
config :monitorex, :max_body_bytes, 10_000
```

Slow requests (past `:slow_request_threshold_ms`) capture bodies even when this is disabled.

Bodies are captured for **outbound** requests of the `:finch` and `:tesla` sources. Phoenix does not
keep the bodies of inbound requests, so inbound events have none, slow or not. A body that was
streamed or already decoded is not captured either: with Tesla, put `Tesla.Middleware.Telemetry`
last, after the middleware that encodes and decodes JSON.

### Memory Management

To prevent unbounded ETS growth in production, Monitorex caps aggregate tables and prunes stale entries:

```elixir
# Maximum entries per aggregate table (hosts, endpoints, routes, consumers)
# When exceeded, oldest entries are dropped during cleanup.
config :monitorex, :max_endpoints, 2_000

# Recent event ring buffers (per direction)
config :monitorex, :max_recent, 500       # outbound
config :monitorex, :max_recent_inbound, 500  # inbound

# Stale entry TTL (aggregate tables)
config :monitorex, :endpoint_ttl, :timer.hours(1)
```

> **Data lifetime:** storage is ETS (in-memory) by default — everything is lost on restart. Enable the SQLite backend for persistence (below). The recent buffers hold `:max_recent` events per direction and **silently evict older events**, which breaks `?selected=` deep links (e.g. `/timeline?selected=1779232233155167`) once an event is evicted.

### Slow Request Tracing

Monitorex can automatically flag and retain detailed traces for slow requests. When a request exceeds the configured threshold, full request/response bodies of outbound requests are captured even if body storage is globally disabled — providing debugging data without the memory overhead of storing all bodies.

```elixir
# Latency threshold in milliseconds (default: 2_000)
config :monitorex, :slow_request_threshold_ms, 2_000

# Maximum slow requests retained per direction (default: 200)
config :monitorex, :max_slow, 200
```

Set `:slow_request_threshold_ms` to `nil` or `0` to disable slow request tracing entirely.

Slow events are stored in separate ETS tables (`:monitorex_slow_outbound` and `:monitorex_slow_inbound`) and exposed via `Monitorex.Storage.list_slow_outbound/1` and `list_slow_inbound/1` for custom dashboards or alerting integrations.

Monitor runtime memory usage:

```elixir
Monitorex.memory_usage()
# => %{tables: %{monitorex_outbound_hosts: %{size: 42, memory_words: 1234}, ...},
#     total_words: 46089, total_kb: 18.53}
```

The **health endpoint** (`GET /monitorex/health`) also exposes current ETS table sizes and total memory under `ets_table_sizes` and `total_ets_memory_words`, and the number of events in the configured storage backend under `stored_events`.

### Storage Backend

By default, Monitorex stores all data in ETS tables (in-memory). You can optionally enable SQLite persistence so metrics survive BEAM restarts:

```elixir
# Use ETS (default)
config :monitorex, :storage_backend, Monitorex.Storage.ETS

# Use SQLite — requires :exqlite in your deps
config :monitorex, :storage_backend, Monitorex.Storage.SQLite
config :monitorex, :sqlite_path, "/var/lib/monitorex/data.db"
```

SQLite is compiled **conditionally** — if `exqlite` is not present, Monitorex logs a warning and falls back to ETS automatically. Add `{:exqlite, "~> 0.29"}` to your `mix.exs` to use it.

Both backends return the same data for the same events. They differ in how much they keep: SQLite ignores the limits under [Memory Management](#memory-management) and keeps events for a time instead:

```elixir
# How long to keep events, and hosts or routes without requests (default: 7 days)
config :monitorex, :sqlite_max_age_seconds, 7 * 24 * 60 * 60
```

- The path must be on a local disk. A missing directory is created. SQLite adds two files next to the database (`-wal` and `-shm`).
- Request and response headers are stored too, redacted as described under [Request/Response Detail Capture](#requestresponse-detail-capture), and bodies if you enable their storage.
- If the database cannot be opened, or stays locked by another program, Monitorex drops events and logs a warning. Your application continues.
- The file does not shrink when events expire, but the space is used again. Run `VACUUM` with the `sqlite3` command to shrink it.
- A database of an older version is upgraded on first use and keeps its data. Older versions cannot read the events of an upgraded database, so keep a copy if you may want to go back.

### Alerts & Notifications

Configure alert rules and notification channels:

```elixir
# Alert thresholds evaluated every cleanup cycle, for each outbound host
config :monitorex, :alerts, [
  # More than 5% errors in the last 5 minutes (the default window)
  %{name: :high_error_rate, condition: :error_rate, threshold: 0.05},
  # No requests to a host that was used before, for 10 minutes
  %{name: :host_down, condition: :host_down, window_seconds: 600},
  # Average latency above 1 second in the last minute
  %{name: :high_latency, condition: :high_latency, threshold: 1_000, window_seconds: 60}
]

# Slack webhook
config :monitorex, :slack_webhook_url, "https://hooks.slack.com/services/..."

# Discord webhook
config :monitorex, :discord_webhook_url, "https://discord.com/api/webhooks/..."

# SMTP (requires {:gen_smtp, "~> 1.2"} in your deps)
config :monitorex, :smtp,
  relay: "smtp.example.com",
  username: "alerts@example.com",
  password: "secret",
  from: "monitorex@example.com",
  to: ["oncall@example.com"]
```

These notifiers receive the alerts of every rule. A rule with its own `:notifiers` uses those
instead, which can also be a webhook that receives the alert as JSON:

```elixir
%{
  name: "Payments are slow",
  metric: :p99_latency_ms,
  op: :gt,
  threshold: 2_000,
  window_seconds: 300,
  min_interval_seconds: 900,
  notifiers: [webhook: "https://hooks.example.com/alerts", email: "payments@example.com"]
}
```

- The conditions are `:error_rate` (0.0 to 1.0), `:high_latency` or `:avg_latency_ms`,
  `:p99_latency_ms`, `:requests_per_min` and `:host_down`. `:condition` and `:metric` are the same key.
- `:host_down` means that your application sent no request to the host for `:window_seconds`. It has
  no `:threshold`, and it also fires for hosts that you just stopped calling.
- The same alert fires again for the same host after `:min_interval_seconds` (default: 300, or
  `config :monitorex, :alert_min_interval_seconds, 600`). Snoozed alerts wait until the snooze ends.
- Slack, Discord and webhooks need no extra package. If your application has `:hackney`, it is used.
- Emails go to port 587 with STARTTLS and a trusted certificate when a user name is set. For another
  port or other TLS settings, see `Monitorex.Notifiers.Email`.

Rules can also be added/removed at runtime via `Monitorex.Alerts.add_rule/1` and `remove_rule/1`. See
`Monitorex.Alerts` for all details.

## Pages

| Page | URL | Description |
|------|-----|-------------|
| Outbound Overview | `/` | Summary cards + host table |
| Outbound Recent | `/outbound_recent` | Live feed with status filter |
| Host Detail | `/host/:host` | Per-endpoint breakdown + recent requests |
| Inbound Overview | `/inbound` | Route table + summary |
| Inbound Consumers | `/inbound_consumers` | Per-consumer stats |
| Inbound Recent | `/inbound_recent` | Live feed with filters |
| Timeline | `/timeline` | Split-pane event inspector with request/response detail |
| Route Detail | `/route/:key` | Consumer breakdown + recent requests |
| Alerts | `/alerts` | Alert summary, firing alerts, history table |

## Prometheus metrics

`http_dashboard/1` serves the metrics at `/monitorex/metrics` below its mount point, for example
`/monitoring/monitorex/metrics`.

> **⚠️ Security warning.** The metrics contain the names of the hosts that your application calls,
> request paths and consumer names. Their access is the same as that of the [REST API](#rest-api): there is
> **no authentication** apart from the pipeline of the scope, and a `Monitorex.Resolver` does not
> protect them. For this reason `api_path: false`, which the installer also sets, disables the metrics too.

To serve the metrics without the REST API, set their path. Do this only if the pipeline, or your
network, restricts who can reach it:

```elixir
http_dashboard api_path: false, metrics_path: "/monitorex/metrics"
```

A Prometheus server cannot log in like a user. If the pipeline of the dashboard requires that, mount
the plug separately, **above** the scope of the dashboard, with an authentication that Prometheus supports:

```elixir
scope "/" do
  pipe_through :metrics_auth
  get "/monitorex/metrics", Monitorex.MetricsPlug, []
end
```

`metrics_path: false` disables only the metrics.

## Health check

`GET /monitorex/health`, also below the mount point, returns 200, or 503 if the Collector does not run
or has more than 10,000 events waiting. The `status` is `degraded`, still with 200, when more than 1,000 events
wait or when the storage backend cannot store events (`storage_ok` is `false`). If the pipeline of the dashboard rejects your probe, because it
requires a login or answers 406 to `Accept: application/json`, mount the plug separately, above the
scope of the dashboard:

```elixir
scope "/" do
  get "/monitorex/health", Monitorex.HealthPlug, []
end
```

## REST API

> **⚠️ Security warning.** Monitorex ships a built-in JSON REST API that mounts **outside** `live_session` with **no authentication** — anyone who can reach your endpoint can read hosts, events, and metrics. It defaults to `api_path: "/api"`, which collides with the API scope of most real apps. **Disable it unless you need it:** pass `api_path: false` to `http_dashboard/1` (see below). The API also sends `Access-Control-Allow-Origin: *`, so it is effectively public even on an authenticated dashboard scope.

Monitorex ships a built-in JSON REST API for programmatic access to telemetry data. The API is auto-mounted at `/api` (configurable via the `:api_path` option in `http_dashboard/1`).

### Endpoints

| Endpoint | Description |
|---|---|
| `GET /api/health` | Health status (same as `/monitorex/health`) |
| `GET /api/hosts` | List all hosts with aggregate stats |
| `GET /api/hosts/:host` | Per-host detail with endpoint breakdown |
| `GET /api/routes` | Inbound route aggregates |
| `GET /api/consumers` | Consumer stats |
| `GET /api/events` | Recent events with filters (see below) |
| `GET /api/events/:timestamp` | Single event detail |
| `GET /api/metrics` | Computed metrics (RPS, error rate, latency quantiles) |

All endpoints return a consistent JSON envelope:

```json
{"ok": true, "data": ...}
```

Errors return:

```json
{"ok": false, "error": "message"}
```

### Query parameters

**Events** (`GET /api/events`):

| Param | Type | Default | Description |
|---|---|---|---|
| `direction` | string | `"outbound"` | `"outbound"` or `"inbound"` |
| `limit` | integer | 50 | Max results (max: 500) |
| `offset` | integer | 0 | Pagination offset |
| `host` | string | — | Filter by host (outbound only) |
| `method` | string | — | Filter by HTTP method (`GET`, `POST`, etc.) |
| `status` | integer | — | Filter by HTTP status code |
| `consumer` | string | — | Filter by consumer (inbound only) |
| `route` | string | — | Filter by route key (inbound only) |
| `since` | ISO 8601 | — | Events after this timestamp |

**Metrics** (`GET /api/metrics`):

| Param | Type | Default | Description |
|---|---|---|---|
| `host` | string | all | Filter to a specific host |
| `window` | integer | 300 | Time window in seconds for RPS/error rate |

`error_rate` is a fraction (`0.05`) over everything that is stored. `window_error_rate` is a
percentage (`5.0`) over the window. With ETS, the window figures can only include the last
`:max_recent` requests of all hosts. If these do not go back to the start of the window,
`window_covered_seconds` is smaller than `window_seconds`, and `rps` is the rate during that time.

### Pagination

Paginated endpoints (`/api/events`) return these response headers:

- `X-Total-Count` — total matching events
- `X-Page-Size` — the limit parameter used
- `X-Page-Offset` — the offset parameter used
- `X-Returned-Count` — actual returned count

### CORS

All endpoints include `Access-Control-Allow-Origin: *` and respond to `OPTIONS` preflight requests.

### Examples

The paths are below the mount path of the dashboard. These examples are for a dashboard at `/`; in
`scope "/monitoring"`, the first one is `/monitoring/api/hosts`.

```bash
# List all hosts
curl http://localhost:4000/api/hosts

# Outbound events filtered by host and status
curl "http://localhost:4000/api/events?direction=outbound&host=api.example.com&status=500"

# Metrics with 5-minute window
curl "http://localhost:4000/api/metrics?window=300"

# Single event by timestamp
curl "http://localhost:4000/api/events/1779232233155167"
```

### Disabling the API

Pass `api_path: false` to `http_dashboard/1` — recommended unless you need programmatic access:

```elixir
http_dashboard api_path: false
```

> The API is mounted inside the scope pipeline. If you keep it, mount it under your own pipeline and/or a dedicated path (see the [Installation Guide](guides/getting_started.md)).

## Asset Pipeline

Monitorex ships pre-built CSS and JS assets. To rebuild them from source:

```bash
mix assets.build
```

Source files are in `assets/css/app.css` and `assets/js/app.js`. The build uses Tailwind CSS v4 and esbuild.

## Development

```bash
git clone https://github.com/GustavoZiaugra/monitorex.git
cd monitorex
mix deps.get
mix compile --warnings-as-errors

# Run tests
mix test

# Run demo server
mix run scripts/demo.exs

# Validate as Phoenix dependency
cd /tmp
mix phx.new demo_monitorex --no-ecto --no-mailer --no-dashboard --no-gettext
cd demo_monitorex
# add {:monitorex, path: "/path/to/monitorex"} to mix.exs
mix deps.get && mix compile
```

## Docs

```bash
mix docs
```

Then open `doc/index.html`.

## License

MIT
