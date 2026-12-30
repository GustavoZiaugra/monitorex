# Installation Guide

This guide integrates Monitorex into a **real** Phoenix application. The README
Quick Start covers the happy path; this guide covers the constraints that trip
up real apps — where the dashboard can be mounted, the pipeline it needs, the
unauthenticated REST API, body capture, and data lifetime.

> **Read this before integrating.** Nearly all Monitorex integration friction
> comes from five requirements:

1. The REST API mounts with **no authentication** and defaults to `/api`,
   colliding with most apps' API scope.
2. The pipeline must fetch the session and must not add your CSP.
3. Tesla-on-Finch **double-counts** every outbound request without `:clients`.
4. Request/response bodies are **dropped** unless you opt in.
5. All data is **in-memory** by default and silently evicted.

## 1. Add the dependency

Add `monitorex` to your `mix.exs`:

```elixir
def deps do
  [
    {:monitorex, "~> 0.9.4"}
  ]
end
```

If you use Req, enable the `:finch` source. Req runs on Finch, so Monitorex
captures Req traffic through Finch telemetry — no extra package is needed.
(The legacy `:req` source requires `req_telemetry`, which pins Req 0.5 and is
not recommended for Req 0.6+.)

Then fetch dependencies:

```bash
mix deps.get
```

## 2. Copy-pasteable setup

The complete "real app" configuration is below. Each block is explained in the
sections that follow.

### `config/config.exs`

```elixir
import Config

config :monitorex,
  # Only the clients you actually use. :phoenix monitors inbound traffic;
  # the rest monitor outbound requests.
  sources: [:tesla, :finch, :phoenix],

  # REQUIRED if Tesla runs on the Finch adapter (very common): Tesla's Finch
  # adapter emits BOTH a Tesla and a Finch telemetry event for the same
  # request. Without this, every outbound request is counted twice.
  clients: [:tesla, :finch],

  # Body capture is OFF by default. Without these, the timeline detail pane
  # shows headers but empty request/response bodies.
  store_request_body: true,
  store_response_body: true,
  max_body_bytes: 10_000,

  # Slow-request tracing retains bodies past this threshold (in ms) even when
  # body storage is disabled.
  slow_request_threshold_ms: 2_000,

  # ETS defaults: 500 recent events per direction. Older events are silently
  # evicted, so deep links like /timeline?selected=1779232233155167 break
  # once the event is evicted.
  max_recent: 500,
  max_recent_inbound: 500

  # Optional: persist across restarts (ETS is the default and is wiped on
  # restart). Requires {:exqlite, "~> 0.29"} in your deps.
  # storage_backend: Monitorex.Storage.SQLite,
  # sqlite_path: "/var/lib/monitorex/data.db"
```

### `lib/my_app_web/router.ex`

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import Monitorex.Router

  # Dashboard pipeline. It needs the session. It must not run your CSP plug:
  # Monitorex's scripts carry no nonce, so a strict-dynamic
  # Content-Security-Policy blocks them. There is no csp_nonce_assign_key
  # option yet.
  #
  # The dashboard adds CSRF protection to its own pages, so
  # protect_from_forgery is not needed here. It does no harm either.
  pipeline :monitoring do
    plug :accepts, ["html", "json"]
    plug :fetch_session
    plug :fetch_live_flash
  end

  # Dedicated host mount — the reliable option in the current release.
  # Point monitoring.example.com at this app, then visit
  # https://monitoring.example.com/
  scope "/", host: "monitoring." do
    pipe_through :monitoring

    # api_path: false — the REST API is unauthenticated and would otherwise
    # mount at /api, colliding with your app's API scope. This also disables
    # the Prometheus metrics (see §4).
    http_dashboard api_path: false
  end
end
```

### `mix phx.server`

```bash
mix phx.server
```

Visit `https://monitoring.example.com/` to see your dashboard, or
`http://monitoring.localhost:4000/` while testing locally. `http://localhost:4000/`
does not match `host: "monitoring."` and shows your own app. With a path prefix
(see below), visit `http://localhost:4000/monitoring`.

The dashboard is mountable under any path prefix — asset and navigation links
are derived from the mount point. The LiveView client connects to your app's
socket endpoint at `/live` by default; pass `:socket_path` to `http_dashboard`
if yours is mounted elsewhere. The socket must receive the session, as in a
generated Phoenix application:

```elixir
# lib/my_app_web/endpoint.ex
socket "/live", Phoenix.LiveView.Socket,
  websocket: [connect_info: [session: @session_options]]
```

## Where it can be mounted

The `http_dashboard` macro emits **scope-relative** routes (`live "/"`,
`get("/dashboard-assets/*path")`, `forward("/api")`), so a path prefix is
supported at the router level:

```elixir
scope "/monitoring" do
  pipe_through :monitoring
  http_dashboard api_path: false
end
```

Asset links, navigation links, and export links are all derived from the
mount point, so the dashboard works fully under a path prefix (or mounted
behind a reverse proxy).

## 4. The REST API: disable it

> **⚠️ Security warning.** Monitorex auto-mounts a JSON REST API **outside**
> `live_session` with **no authentication**. It defaults to `/api` — the path
> most real apps already use for their own API. Anyone who can reach your
> endpoint can read hosts, events, and metrics.

Unless you need it, disable it:

```elixir
http_dashboard api_path: false
```

If you do need it, keep it off the dashboard scope and mount the plug yourself
under your own pipeline and/or a dedicated path. If that path is below the one of
the dashboard, as here, the API scope must come **first**. After the dashboard
scope, `/monitoring/api/hosts` would open a dashboard page:

```elixir
# Before the dashboard scope, which keeps http_dashboard api_path: false
scope "/monitoring/api" do
  pipe_through :api  # your authenticated API pipeline
  forward "/", Monitorex.ApiPlug
end
```

(When `http_dashboard` mounts it itself, `:api_path` is **scope-relative** — the
default `/api` becomes `/monitoring/api` inside `scope "/monitoring"`.)

The API also sends `Access-Control-Allow-Origin: *` on every response and
answers `OPTIONS` preflights, so it is effectively public even if your
dashboard scope is authenticated.

The Prometheus metrics at `/monitorex/metrics` contain host names, paths and
consumers, with no authentication of their own either. `api_path: false` disables
them too. To use them, restrict the access in the pipeline or mount the plug under
your own, above the scope of the dashboard:

```elixir
scope "/" do
  pipe_through :metrics_auth  # for example a plug that checks a bearer token
  get "/monitorex/metrics", Monitorex.MetricsPlug, []
end
```

## 5. Pipeline requirements

Two things must be true of the pipeline the dashboard scope runs through:

- **It fetches the session** (`plug :fetch_session`). The page carries a CSRF
  token that belongs to the session, and the LiveView socket refuses connections
  without it. The dashboard runs `Plug.CSRFProtection` for its own pages, so
  `protect_from_forgery` in your pipeline is optional.
- **No CSP plug** (if your app enforces a `strict-dynamic` Content-Security-Policy).
  Monitorex serves its script without a nonce and `http_dashboard` has no
  `csp_nonce_assign_key` option yet — Oban.Web's `oban_dashboard/2` has one and
  is the pattern to follow. Until then, keep the dashboard on a pipeline that
  does not apply your CSP headers.

The `:monitoring` pipeline in the example above satisfies both. Phoenix's
`:browser` pipeline does too, unless you added a CSP plug to it.

To restrict access, configure a `Monitorex.Resolver` or put the authentication
plug of your app in the pipeline. The plug also covers the REST API, the metrics
and the health check; the resolver covers the pages and the CSV/JSON exports only.

A load balancer cannot log in. If the pipeline requires it, mount the health check
separately, above the scope of the dashboard:

```elixir
scope "/" do
  get "/monitorex/health", Monitorex.HealthPlug, []
end
```

## 6. Deduplication (Tesla on Finch)

If you use Tesla on the Finch adapter — Tesla's most common adapter — **both**
`[:tesla, :request, :stop]` and `[:finch, :request, :stop]` fire for the same
request. Without dedup, every outbound request is recorded twice.

This is **required**, not optional, whenever Tesla runs on Finch:

```elixir
config :monitorex, :clients, [:tesla, :finch]
```

The `:clients` list must contain **both** `:tesla` and `:finch`. The request is
then recorded as a `:finch` event. Req traffic is already covered by `:finch`; add other
clients only if they emit their own telemetry events.

## 7. Body capture and slow-request tracing

`store_request_body` / `store_response_body` default to `false`. Without them,
the timeline detail pane shows request/response **headers** but empty
**bodies** — it looks broken, but Monitorex is just not storing bodies.

Only the bodies of **outbound** requests can be captured. Phoenix does not keep the
bodies of inbound requests, so inbound events never have any.

```elixir
config :monitorex,
  store_request_body: true,
  store_response_body: true,
  max_body_bytes: 10_000
```

Slow-request tracing is independent: requests exceeding
`:slow_request_threshold_ms` (default `2_000`) capture and retain full bodies
even when body storage is globally disabled. Bodies larger than
`:max_body_bytes` (default `10_000`) are truncated.

Set `:slow_request_threshold_ms` to `nil` or `0` to disable slow tracing.

## 8. Data lifetime

Monitorex defaults to **ETS storage (in-memory)**:

- Everything is lost on BEAM restart. For persistence, enable the SQLite
  backend (add `{:exqlite, "~> 0.29"}` to your deps):

  ```elixir
  config :monitorex, :storage_backend, Monitorex.Storage.SQLite
  config :monitorex, :sqlite_path, "/var/lib/monitorex/data.db"
  ```

- Recent-event buffers hold `:max_recent` (default `500`) events per direction.
  Older events are **silently evicted** during the cleanup cycle — this breaks
  deep links such as `/timeline?selected=<timestamp>` once the event is gone.

## 9. Verify your install

```bash
mix compile
mix phx.server

# Health check (no auth). It is below the path where the dashboard is mounted.
curl http://localhost:4000/monitoring/monitorex/health   # scope "/monitoring", as the installer does
curl http://monitoring.localhost:4000/monitorex/health   # scope "/", host: "monitoring."
```

The health endpoint reports Collector status, ETS table sizes, and total ETS
memory. With `api_path: false` the REST API endpoints are disabled by design.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| The page reloads again and again, or never updates | The LiveView socket does not receive the session | Pass `connect_info: [session: @session_options]` to `socket "/live"` in your endpoint and `plug :fetch_session` in the pipeline (see §5) |
| Script blocked / CSP violation | `strict-dynamic` CSP; Monitorex scripts have no nonce | Serve the dashboard through a pipeline without your CSP plug (see §5) |
| Outbound counts are 2× | Tesla on Finch adapter without dedup | `config :monitorex, :clients, [:tesla, :finch]` (see §6) |
| Empty bodies of outbound requests in the detail pane | Body capture off by default | `store_request_body: true`, `store_response_body: true` (see §7) |
| `?selected=` deep link shows nothing | Event evicted from the 500-event recent buffer | Raise `:max_recent`, or check before cleanup (see §8) |
| All data gone after restart | ETS (in-memory) is the default backend | Enable the SQLite backend (see §8) |
| `/api` collides with your API scope | REST API defaults to `/api`, unauthenticated | `http_dashboard api_path: false` (see §4) |
