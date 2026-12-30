# Changelog

## Unreleased

### Added

- `GET /monitorex/metrics`, which the README described, with the new
  `Monitorex.MetricsPlug`. The metrics contain host names, paths and consumers. They
  are mounted together with the REST API and are as open as it is: only the pipeline
  protects them. `api_path: false` also disables them. The new `:metrics_path` option of
  `http_dashboard/1` sets their path, enables them without the REST API, or disables them.
- `Monitorex.Storage.list_endpoints/0`, and an optional callback of the same name for
  storage backends.
- The health check returns `storage_backend`, `stored_events` and `storage_ok`. Its status
  is `degraded` while the backend cannot store events. `/metrics` of the REST API returns
  `window_covered_seconds`, and hosts and routes have a `:last_seen`.

### Fixed

Collected events:

- With `clients: [:tesla, :finch]`, a request of Tesla on Finch is counted once. It
  was always counted twice. The `:finch` event is kept.
- Inbound requests that raise, throw, or exit in a controller are recorded, with the
  status that Phoenix sends. They were missing. The error of the event is only the
  name of the exception, because its message can quote headers and parameters.
- A request through a forwarded Phoenix router is counted once.
- Tesla requests that fail to connect count as errors. They looked like successful
  requests without a status.
- Tesla events show the request headers that were sent. They showed the response
  headers. The usual headers are redacted.
- Tesla events have request and response bodies, if body storage is enabled or the
  request is slow. The documentation now says that inbound events have no bodies.
- Streamed responses are recorded with their status and headers, so HTTP errors count:
  Req with `into: collectable`, and `Finch.stream/5` on HTTP/1 with any accumulator.
- An event that cannot be recorded no longer stops the monitoring of all outbound
  requests until the next health check. This happened with streamed responses that
  collect decoded items or keep the headers in a map. Such events are now recorded,
  and any other failure is logged at most once a minute.
- Paths of Finch and Req requests are grouped like those of Tesla, so `/users/1` and
  `/users/2` are one endpoint, `/users/:id`. The URL of the event keeps the real path.
- Words of 8 letters or more, such as `/customers`, are no longer grouped as
  `/:token`. A token must have a digit.
- `:max_endpoints_per_host` (default 200) works. It had no effect. Further paths of a
  host are counted as `/:other`.

Storage:

- p50, p95 and p99 no longer disappear a few seconds after a host or route has
  received ten requests. They are computed from its newest 200 requests, and
  requests with the same duration all count.
- `Monitorex.Storage.get_event/1` and `GET /api/events/:timestamp` find the events
  of the lists with the ETS backend. They never did, because ETS stored events under
  another timestamp. If two events happen in the same microsecond, one of them moves
  to the next free one.
- The memory of the ETS backend no longer grows with each host and route that was
  ever seen, nor with each request if `clients: [:tesla, :finch]` is set. The
  `:dedup_ttl` option, in seconds, now has an effect.
- The SQLite backend returns the same data as ETS:
  - The home page no longer returns 500.
  - Events keep their source, full URL, error, and headers.
  - Hosts and routes have percentiles.
  - The endpoints of a host no longer include those of hosts with a similar name, and
    are correct for IPv6 addresses.
- With the SQLite backend, alerts fire, and the Prometheus metrics are not empty.
- The SQLite backend no longer stops your application. Without `exqlite`,
  Monitorex uses ETS, as documented. A missing directory is created. If the
  database cannot be opened, events are dropped and a warning is logged.
  In a release, each of these stopped the whole node.
- The SQLite backend records thousands of events per second instead of about a
  hundred, and no longer rewrites the whole file every five seconds.
- An event that SQLite cannot store because the database is locked is logged.
  It was lost silently.

Alerts, metrics and health check:

- The alert configuration of the README works. Rules with `:condition` were ignored
  without a message, and nothing read `:slack_webhook_url`, `:discord_webhook_url`
  and `:smtp`. Rules without `:notifiers` now use these settings. **If you have such
  a configuration, alerts will start to arrive after the upgrade.** `:op` defaults to
  `:gt` and `:window_seconds` to 300. A rule that is not valid is reported in the log.
- Alert metrics cover the requests of the last `:window_seconds`. They covered all
  requests since the host was first seen, so an old burst of errors kept a rule
  firing, and `:requests_per_min` was the total number of requests.
- `:min_interval_seconds` of an alert rule is used. Only the global
  `:alert_min_interval_seconds` was.
- `:host_down` no longer fires for every host, and does not need `:threshold` and `:op`.
- A mistake in an alert rule no longer crashes the Collector, which lost all data in
  ETS each time.
- `Monitorex.Alerts.add_rule/1` and `remove_rule/1` change which rules are evaluated.
- A snoozed alert no longer fires or notifies until the snooze ends.
- Alerts that fire at the same time are all kept in the history.
- Email alerts are sent. The message was not valid for `gen_smtp`, and its results
  were not understood. Logging in requires STARTTLS with a trusted certificate.
- Slack, Discord and webhook alerts work without `hackney`, which was needed but not
  documented.
- The health check no longer reports `degraded` once the recent tables are full, which
  is their normal state. `uptime_seconds` is the uptime of the Collector instead of 0,
  and the check answers while the Collector is busy, where it returned 500.
- The pipeline of the README, the guide and the installer accepts JSON, so that the
  health check no longer answers 406 to `Accept: application/json`. Add `"json"` to
  the `:accepts` plug of an existing pipeline if you need this.

Dashboard:

- Open pages update every 2 seconds, as documented. The timer ran, but the page
  never queried the storage again. Each update also asks `resolve_access/1` of the
  configured resolver, so that a user whose access has ended does not see new data.
- Pagination works. Page 2 of the recent feeds opened the outbound overview, and
  page 2 of a host or route page crashed.
- The node, host, consumer, and route filters work in the browser. They were not
  inside a form, so the LiveView client raised an error. An empty host field
  removes the filter.
- Typing in the search box of the timeline filters the events instead of crashing
  the page. The host field and the search box keep the focus while you type.
- The search and the filters of the timeline cover the whole recent buffer
  (`:max_recent` and `:max_recent_inbound`), not only the newest 100 events.
- Opening an event with a compressed or binary body no longer crashes the timeline,
  which shows the size of the body instead. Bodies are cut between characters.
- Hosts and routes in the overviews link to their detail pages.
- The error rates of hosts and routes were shown 100 times too small.
- Hosts, routes, consumers, and searches with characters such as `&`, `+`, or `#`
  no longer break sorting, filters, and pagination.
- The sorted column shows its arrow, and sorting consumers by average latency
  gives the right order.
- Unknown URL parameters, such as `utm_source`, and malformed values no longer
  cause an error page.
- The client column of the outbound overview is filled.
- With `:cluster_mode`, page 2 and later of the recent feeds no longer skip events.

REST API and exports:

- The `method`, `status`, and `since` filters of `/events` apply before `limit` and
  `offset`, so no matching events are missing, and `X-Total-Count` counts all of
  them.
- `/metrics?host=` also applies to the figures of the window, `error_rate` is filled
  without a host too, and the window is no longer limited to 500 requests.
  `window_covered_seconds` tells how much of the window the stored events cover.
  `rps` is computed over that time.
- `/hosts` returns `last_seen`, which was always `null`.
- Array parameters such as `status[]=1` count as absent, where they returned 500.
  `limit=abc` gives the default of 50 events instead of 1.
- The export buttons export what the page shows, with its host, route, direction,
  and filters. The export of a host page always returned 404, the one of a route
  page held the consumers of all routes, and the one of the timeline held only
  outbound events.
- `avg_latency` in the export of consumers is filled.

Installer and guide:

- `mix monitorex.install` can run again. It leaves a router that already mounts the
  dashboard alone; it added a second dashboard, which did not compile.
- `--path admin/mx` is written as `/admin/mx`.
- The guide and the installer say that an API scope below the dashboard path must
  come before the dashboard scope. The guide has the right URLs for the health
  check and for local testing.

### Changed

- SQLite databases are upgraded when they are opened, and keep their data. Monitorex
  0.9.4 and older cannot read the events of an upgraded database. Copy the file
  before the update if you may want to go back.
- SQLite databases now contain the redacted headers, the URLs and the errors of
  requests, as the memory of the ETS backend does.
- SQLite creates two more files next to the database, with the suffixes `-wal` and
  `-shm`. The file no longer shrinks when events expire, but reuses the space.
- `Monitorex.Storage` lists and counts recent events with three more filters:
  `:method`, `:status`, and `:since`. A custom storage backend must apply them too.
- All lists of the storage have a stable order.
- The "Cluster > Nodes" menu entry is gone. There is no such page, and it opened the
  outbound overview.
- In Prometheus, `monitorex_requests_total` and `monitorex_errors_total` have the type
  `counter` instead of `gauge`.
- `:alert_name` of an alert is always a string, and the log messages of the notifiers
  no longer contain the URL of a webhook, which is a secret.

### Upgrade notes

- Request counts can fall and error rates can rise, because duplicates are gone and
  failures are counted. Review the thresholds of your alerts.
- `resolve_access/1` of your resolver now runs every 2 seconds for each open page.
  Keep it fast, for example without a slow query.
- Outbound endpoints can have other names than before. Rows of the SQLite backend
  keep the old ones.

## 0.9.4 (2026-12-29)

### Security

- The CSV and JSON exports now obey the configured `Monitorex.Resolver`. Users
  whom the resolver forbids access to the dashboard could still download the
  exports. They are now redirected, as on the dashboard. If you protect the
  dashboard with an `:on_mount` hook instead of a resolver or a plug, also
  configure a resolver, because hooks do not run for exports.
- `:read_only` users can no longer acknowledge or snooze alerts. The buttons are
  hidden and the server ignores the events.
- Request methods, paths, headers, and consumer names that are not valid UTF-8,
  and request methods that the application does not know, no longer break the
  dashboard, the REST API, or the exports. Any client that could reach the
  application could trigger this. Invalid bytes are shown as `�`. This works
  with both storage backends, also for rows that are already in a SQLite
  database.
- User names and passwords in outbound URLs are no longer stored, neither in the
  URL of an event nor in its host, path, or error message. This includes URLs
  without a scheme. Passwords must be percent-encoded, as in any URL: the rest of a
  password after a raw `/`, `?` or `#` cannot be told from a path.
- URLs in the stored request and response headers, such as `location` and
  `referer`, are redacted in the same way, for inbound requests too.
- Names in `:sensitive_query_params` now match in any case, so `API_KEY` is
  redacted like `api_key`. Sensitive parameters are also redacted in the fragment
  of a URL and in error messages.
- Links to a host or route page with invalid UTF-8 in the path open that page. The
  LiveView crashed and reconnected again and again.
- The `mount_prefix` of dashboard links can no longer be set by a URL parameter.

### Fixed

- The dashboard connects its LiveView with the pipeline of the README and the
  installer, where the page reloaded forever, and with the `:browser` pipeline of
  a Phoenix application, where `app.js` returned 403. The dashboard now adds CSRF
  protection to its own routes. You do not have to change your router.
- `resolve_user/1` of a resolver receives the `Plug.Conn` of the request. It
  received an empty one, so the resolver of the README crashed every page.
- The bundled JavaScript client is built from LiveView 1.2.18, the version in the
  lockfile.

### Changed

- With the SQLite backend, the `method` of an event is a string such as `"GET"`,
  as with ETS. It was an atom.
- The value that `resolve_user/1` returns is part of the dashboard page, in
  encrypted form. Return a small map.
- `resolve_refresh/1` is documented as never called, which was always the case.

## 0.9.3 (2026-12-29)

Maintenance release. The library code is the same as in 0.9.2.

### Changed

- CI now also covers Elixir 1.18 and 1.19, and development uses Elixir 1.20.5
  and OTP 29.2.1.
- Updated `meck` to 1.3.0 (test-only).
- Fixed a race in the Collector handler tests that made them fail now and then.

## 0.9.2 (2026-12-29)

### Security

- Fixed an SQL injection in the optional SQLite storage backend. The
  `status_class`, `consumer`, and `route` filters, which the REST API reads from
  the query string without authentication, are now bound parameters. The default
  ETS backend was not affected.
- The REST API no longer converts the `status_class` parameter to an atom. Atoms
  are never freed, so repeated requests could stop the VM.
- Raised dependency floors to versions without known advisories:
  - `mint >= 1.12.2`: CVE-2026-144982 (CRITICAL), CVE-2026-140329 (HIGH),
    -134902, -142018, -143856, -144881, and -155482.
  - `phoenix >= 1.8.18`: CVE-2026-121807 (HIGH).
  - `phoenix_live_view >= 1.2.17`: CVE-2026-134907 (HIGH), -144442, -147458, and
    -144882.
  - `plug >= 1.20.5`: CVE-2026-130409 and -135639 (HIGH). The lockfile uses
    1.21.0, which also fixes CVE-2026-155471 (LOW).
  - `hackney >= 4.14.0` (optional): CVE-2026-141131, -147783, and -150083 (HIGH).
- Updated the lockfile for advisories in `db_connection` 2.10.3 (HIGH) and `hpax`
  1.1.1.

### Fixed

- Requests that fail without a response, such as refused connections and
  timeouts, now count as errors in host, endpoint, route, and consumer
  statistics and in `/api/metrics`. An unreachable host used to show a 0% error
  rate, so `:error_rate` alerts did not fire for it.
- With the SQLite backend, a `route` filter that is not a `METHOD:/path` key
  returns no events instead of raising.

### Changed

- `igniter` 0.9 is now supported alongside 0.8.5+.
- Added `Monitorex.Event.error?/1`.
- Updated dependencies: `bandit` 1.16.0, `exqlite` 0.44.0, `hackney` 4.15.0,
  `lazy_html` 0.1.17, `meck` 1.2.2, `phoenix` 1.8.19, `phoenix_live_view` 1.2.18,
  and transitive dependencies.
- Tests now run real Finch and Hackney requests and every mounted dashboard
  route.

### Upgrade notes

- Error rates can rise after upgrading, because failed connections are now
  counted. Review `:error_rate` alert thresholds.

## 0.9.1 (2026-11-23)

### Security

- Patched dependency advisories: `phoenix` 1.8.17 (EEF-CVE-2026-128361,
  EEF-CVE-2026-129344), `phoenix_html` 4.4.0 (EEF-CVE-2026-117645), and
  `phoenix_live_view` 1.2.15 (EEF-CVE-2026-126334).

### Changed

- Updated dependencies: `bandit` 1.15.0, `finch` 0.25.0, `plug` 1.20.4,
  `hackney` 4.12.2, `telemetry` 1.4.3, `websock_adapter` 0.7.2,
  `webtransport` 0.5.12, and transitive dependencies.
- Dropped OTP 26 from the CI test matrix: `hackney` 4.12 pulls `quic` 3.2,
  which requires OTP 27+. CI now covers Elixir 1.15 and 1.17 on OTP 27 and
  Elixir 1.20 on OTP 29.

## 0.9.0 (2026-10-28)

### Security

- Patched dependency advisories: `plug_crypto` 2.2.1 (CVE-2026-105963),
  `req` 0.7.5 (CVE-2026-49755 / -49756), `mint` 1.11.0 (CVE-2026-82728,
  -82729, -82672, -91043, -92103, -94194), `hackney` 4.9.1 (CVE-2026-115693
  and related advisories), `lazy_html` 0.1.13 (CVE-2026-92106), and `igniter`
  0.8.5 (CVE-2026-82584).
- Added dependency floors for `mint >= 1.10.2`, `finch >= 0.24.0`, and
  `plug_crypto >= 2.2.1` to keep known HTTP/crypto advisories out of downstream
  resolutions. Some of the advisories above are optional or test-only
  dependencies (`req`, `hackney`, `lazy_html`, `igniter`); the runtime floors
  are Mint, Finch, and Plug.Crypto.

### Changed

- The Igniter installer now maps Req applications to the `:finch` source and
  no longer adds `req_telemetry`. Req runs on Finch, and `req_telemetry` pins
  Req 0.5, which is affected by CVE-2026-49755.
- The smoke test now uses Bandit instead of Plug.Cowboy.
- Updated Phoenix, Phoenix LiveView, and related runtime dependencies
  (`phoenix` 1.8.16, `phoenix_live_view` 1.2.13, `phoenix_pubsub` 2.4.1,
  `websock_adapter` 0.7.0).

### Fixed

- Finch telemetry now extracts Req streaming accumulators, classifies Finch
  connection errors as server errors, and captures HTTP/1 async requests such
  as `Req.get!(url, into: :self)` without double-counting synchronous requests.
  Async receive exceptions are captured, and their duration includes pool,
  send, and receive phases rather than receive time only.

### Upgrade notes

- **Applications using Finch must use >= 0.24.0.** Hosts pinned below that must
  upgrade before adopting this release; Finch 0.23 with Mint 1.11 can reuse a
  timed-out HTTP/1 connection.
- **Req applications now use the `:finch` source.** The installer no longer
  adds `req_telemetry`; Req 0.6+ users should rely on Finch telemetry. The
  legacy `:req` source remains available for projects that already depend on
  `req_telemetry`.
- **Async HTTP/1 Req streams (`into: :self`) are captured; HTTP/2 async streams
  are not.** Finch does not emit a request-level event for HTTP/2 async
  requests, so those remain outside the dashboard.

## 0.8.1 (2026-08-30)

### Security

- **Dependency bump for security advisories** — phoenix 1.8.9→1.8.13, phoenix_live_view 1.2.7→1.2.11 (fixes EEF-CVE-2026-64941 open redirect), hackney 4.6.0→4.7.4, exqlite 0.39.0→0.40.0, plus transitive bumps (cowboy, cowlib, hpax, mint, plug_crypto, ranch, quic, webtransport, spitfire). Resolves advisories for mint, hpax, cowboy, phoenix_live_view (#140).

### Fixed

- **Credo findings and formatting drift resolved** — single-clause `with/else` blocks converted to `case` in the Igniter install task (`lib/mix/tasks/monitorex.install.ex`), variable rebinding removed in 9 test blocks, and `mix format` normalized across `lib` and `test` (#139).

### Changed

- **Test coverage** — install task now covers 3-arg and bare Finch adapter detection; test hygiene improvements across LiveView component, API, storage and notifier suites (#139).

## 0.8.0 (2026-08-01)

### Breaking

- **Dashboard is mountable at any path prefix** — the mount contract was broken for any non-root scope (#107, #119). Nav links, asset hrefs, export links and the LiveView socket path are now derived from the mount point (`conn.script_name` + router scope). The previous root-only constraint is removed; `http_dashboard/1` gains a `:socket_path` option. Rebuild asset/nav links as needed if you relied on the old root-absolute hrefs (#119, #125, #132).
- **LiveView client is now shipped** — the dashboard previously rendered without any Phoenix client (no `LiveSocket`), so `phx-click` bindings were inert and the UI never updated. `priv/static/app.js` now bundles the LiveSocket client; the layout emits a CSRF token meta and the host socket path (#101, #119).

### Added

- **Igniter installer** — `mix igniter.install monitorex` sets up the dependency, router mount (`scope "/monitoring"` + dedicated pipeline without `protect_from_forgery`), source detection (tesla/finch/req), Tesla-on-Finch dedup, and `api_path: false` (#114, #122).
- **Outbound nav section** — the sidebar now groups Outbound (Overview, Recent), Inbound, Analysis (Timeline, Alerts), and Cluster symmetrically (#112, #124).
- **`http_dashboard` `:socket_path` option** — override the host LiveView socket path (default `"/live"`).
- **Runtime warning when `:req` source is misconfigured** — modern Req (0.5+) doesn't emit `[:req, :request, :pipeline, :stop]`; monitorex now warns at boot when `:req` is enabled without `req_telemetry`, and documents the `:finch` alternative (#129, #134).

### Fixed

- **Host apps could not boot** — `:hackney` was in `extra_applications` despite being `optional: true`, forcing every host to include hackney (#102, #116).
- **AlertHistory crashed on every cleanup** — the cleanup handler called the public API from inside the GenServer process (`process attempted to call itself`), restart-looping and discarding alert state (#108, #117).
- **LiveView interactive layer restored** — `phx-target={@myself}` was missing on 30+ bindings across the timeline, outbound/inbound recent, and shared `Core` components; `push_navigate` was called with bare query strings; `find_selected` only searched the visible page; the timeline search box emitted an untargeted `phx-keyup` (#103, #104, #110, #111, #120).
- **Export links were root-absolute** — `export_button` hrefs ignored the mount prefix, so CSV/JSON exports broke under a scope mount (#127, #132).
- **Outbound Overview node selector crashed the LiveView** — `Core.node_selector` emitted a `select_node` event with no handler; the dropdown now filters the host table (#128, #133).
- **Finch telemetry dropped request/response headers and bodies** — the Req adapter returns the response as a `{status, headers, body, trailers}` tuple; headers/bodies (iodata) are now extracted, redacted and stored when body capture is enabled (#126).
- **Demo seeded aggregates with wrong timestamps** — `scripts/demo.exs` seeded `last_seen` in milliseconds while the storage layer prunes in microseconds, so every host/route/consumer was evicted immediately; the demo now renders full data (#136, #137).
- **`immutable` cache on unversioned asset URLs** — assets are now versioned (`app.css?v=<hash>`) so browsers don't pin stale bundles for a year (#109, #119).
- **CI flaky tests** — the alerts notifier tests raced the background collector's debounce; the timeline status-filter test matched raw status digits in epoch timestamps; both are stable now (#115, #121, #123).
- **Removed the broken `priv/` demo** — `priv/demo_app.ex`/`demo_router.ex`/`run_demo.exs` referenced nonexistent modules; the working demo is `scripts/demo.exs` (#130, #135).

### Changed

- **CI is enforced** — credo no longer runs with `|| true`, and the `test` job is a required status check on `main` (#115, #121).
- **README screenshots refreshed** — outbound overview, host detail and timeline now show the new nav and live data.
- **Docs** — real installation guide covering path-prefix mounts, `api_path`, CSP, pipeline requirements, Tesla/Finch dedup, body capture and data lifetime (#113, #118).
- **Test hygiene** — `on_exit` cleanup for config leaks in alert-history and alerts tests (#131, #135).

## 0.7.2 (2026-07-28)

### Fixed
- **OTP 29 crash** — `compute_percentiles/1` now guards all ETS operations with `try/rescue` to prevent GenServer termination when the cleanup timer fires during test table resets (#98)
- **Flaky webhook test** — register `on_exit` cleanup immediately after `Application.put_env` so config is cleaned up even on assertion failure (#99)

### Changed
- Dependency bumps: `credo` 1.7.18→1.7.19, `db_connection` 2.10.1→2.10.2, `exqlite` 0.37.0→0.39.0, `floki` 0.38.3→0.38.4 (#98)

## 0.7.1 (2026-07-24)

### Security
- **hackney** `~> 1.18` → `~> 4.5` — fixes CVEs CVE-2026-47075, CVE-2026-47076, CVE-2026-47069, CVE-2026-47071 (#96)
- **phoenix_live_view** `~> 1.1` → `~> 1.2` — latest 1.2.7 with ongoing security support (#96)
- **tailwind** `~> 0.4.1` → `~> 0.5` — latest 0.5.1 (#96)
- Transitive dependency updates: `certifi`, `cowboy`, `cowlib`, `idna`, `parse_trans`, `phoenix`, `plug`, `plug_cowboy`, `websock_adapter` (#96)

## 0.7.0 (2026-06-21)

### Added
- **Support for Elixir 1.20.0 and OTP 29** — CI matrix expanded to include `elixir: '1.20', otp: '29'` (#83)
- **CI smoke test pipeline** — route-level acceptance smoke test hits every dashboard route in CI (#91)
- **AGENTS.md** — test conventions, architecture notes, and tooling commands for contributors (#90)

### Changed
- **Test coverage** increased to 93.51% across all modules (#89)
- **Code quality** — resolved all Credo strict-mode warnings (#88):
  - `String.to_atom/1` → `String.to_existing_atom/1` in `DashboardLive.atomize_keys/1`
  - Replaced `length/1` comparisons with empty-list checks in tests
  - Added `# credo:disable-for-next-line` annotations for intentional runtime atom creation in tests
- Local development tool-versions updated to Elixir 1.20.0-otp-29 and Erlang 29.0

### Fixed
- Elixir 1.20 compatibility: pinned bitstring size variable in `EventHandler.truncate_body/2` with `^max` to satisfy new hard deprecation
- Removed unused `Logger` require in `AlertHistory`
- Removed unreachable nil clauses in `TimelinePage` that Elixir 1.20's compiler now correctly flags

### Security
- Audited and updated dependencies to latest patch/minor versions (#87):
  - `phoenix` 1.8.5 → 1.8.7
  - `phoenix_live_view` 1.1.28 → 1.1.31
  - `telemetry` 1.4.1 → 1.4.2
  - `jason` 1.4.4 → 1.4.5
  - `exqlite` 0.36.0 → 0.37.0
  - `ex_doc` 0.40.1 → 0.40.3
  - `floki` 0.38.1 → 0.38.3
  - `req` 0.5.17 → 0.5.18
  - `plug` 1.19.1 → 1.19.2
  - `mint` 1.8.0 → 1.9.0
  - `cowboy` 2.13.0 → 2.14.0
  - `cowlib` 2.16.0 → 2.16.1
  - `elixir_make` 0.9.0 → 0.10.0

## 0.6.0 (2026-05-24)

### Added
- **Alert Center UI** — `/alerts` page with summary cards, firing alerts list, and history table with status badges, acknowledge, and snooze controls (#69)
- **Alert History** — GenServer-backed ETS storage for alert records with ack, snooze, expire, and automatic trim (#69)
- **Native Notifications** — Slack, Discord, and Email notifiers with debounced dispatch via `Monitorex.Notifier` behaviour (#69)
- **Slow Request Tracing** — automatic capture of request/response bodies for requests exceeding `:slow_request_threshold_ms`, stored in separate ETS tables (#70)
- **Persistent Storage Backend** — optional SQLite adapter via `Monitorex.Storage.Backend` behaviour; ETS remains default, zero breaking changes (#71)
- **REST API** — programmatic JSON access to hosts, routes, events, consumers, and metrics with pagination and CORS (#72)
- **CSV/JSON Export** — download any dashboard view as `.csv` or `.json` from the UI (#73)
- **Alert Runtime CRUD** — `add_rule/1`, `remove_rule/1`, `list_rules/0` for dynamic alert configuration at runtime (#69)

### Changed
- ETS table operations now guarded against `:undefined` to prevent crashes when tables are absent during tests or race conditions (#69, #70)
- `exqlite` added as `optional: true` dependency for SQLite backend (#71)
- `:hackney` and `:gen_smtp` added as `optional: true` for native notification dispatch (#69)

### Fixed
- Dialyzer contract for `tag_slow_request/2` corrected to accept `any()` metadata (#70)
- Integration test dedup flow ETS cleanup extended to include slow tables (#70)

## 0.5.1 (2026-05-16)

### Fixed
- Timestamp normalization: event handlers and collector now store `System.system_time(:microsecond)` instead of `System.monotonic_time()` — fixes timestamps showing dates from 1970 and broken timeline time-ago buckets (#66)
- Inbound Consumers page crash (`KeyError :avg_latency`) — compute average latency from `total_duration / requests` (#66)
- Demo seed data: seed 15 inbound recent events so inbound pages aren't empty; use real epoch timestamps for all `last_seen` values (#66)
- Cleanup `format_duration/1` unreachable clause flagged by Dialyzer (#66)

## 0.5.0 (2026-05-13)

### Added
- Configurable max event limits and `Monitorex.memory_usage/0` helper — `:max_endpoints`, `:max_recent`, `:max_recent_inbound`, `:endpoint_ttl` (#57, #60)
- Req HTTP client telemetry handler — capture Req requests via `source: :req` (#55, #58)
- ExDoc documentation with full API reference and Getting Started guide (#56, #59)
- Memory management documentation in README — `:max_endpoints`, ETS pruning, memory_usage/0 (#61)

### Fixed
- Req telemetry handler: Req 0.5.x removed built-in telemetry — now uses `req_telemetry` package events (`[:req, :request, :pipeline, :stop]`) (#55, #63)
- CI flakiness: integration test now restores ETS tables instead of stopping Collector globale (#62)
- hex.pm badges and published docs link in README (#54)

### Changed
- Removed auto-publish workflow — Hex releases now manual only (#53)

## 0.4.0 (2026-05-13)

### Added
- Timeline revamp: time-grouped sections (Just now, 1m ago, etc.), search bar, status/method filters (#51)

### Fixed
- ex_doc availability in all envs for `mix hex.publish` docs task (#50)
- Removed `priv/assets` from package files (directory doesn't exist)

### Changed
- Replaced placeholder screenshots with real dashboard screenshots in README

## 0.3.0 (2026-05-08)

### Added
- Timeline split-pane dashboard (Concept A) — `/timeline` page with vertical event list + request/response inspector
- Header redaction via `HeaderRedactor` — sensitive headers (authorization, set-cookie, x-api-key) auto-masked
- Request/response body capture and display in detail view
- Health check endpoint (`GET /monitorex/health`) with Collector status, queue depths, ETS sizes
- Prometheus metrics exporter (`GET /monitorex/metrics`) — requests, errors, latency, ETS sizes
- Alert webhooks with configurable thresholds (error_rate, host_down, high_latency) and debounced dispatch
- ErrorBoundary LiveComponent for graceful crash recovery
- Error boundary CSS card with retry button

### Changed
- `status_chip_class/2` extracted to `Monitorex.Components.Live.Helpers` (removed duplication across inbound/outbound pages)
- Sort/filter/pagination state persisted in URL query params across all pages
- Responsive layout revamp: sidebar collapse on mobile, card-based table layout below 768px
- ETS prune/cleanup uses `System.convert_time_unit/3` — fixes TTL bug where hosts were always deleted

### Fixed
- TTL bug: `prune_set` compared nanoseconds vs milliseconds, causing all entries to be immediately evicted
- Dedup bug: same nanoseconds-vs-milliseconds confusion in `prune_dedup`
- `Assets.init/1` now ignores opts keyword list (was crashing Phoenix dev mode)
- Assets path now works when mounted under root scope

### Tests
- 355+ tests across all modules
- Integration tests for Tesla, Finch, Phoenix pipeline
- Performance/load tests for Collector throughput and memory usage
- Cluster support with multi-node test infrastructure
- 6 new test suites: application, authentication, event, helpers, layouts, resolver

## 0.2.0 (2026-04-xx)

### Added
- Sortable data tables with URL-persisted sort/filter state across all pages
- Cluster support: multi-node telemetry aggregation with merge strategies
- Responsive mobile layout: collapsible sidebar, card-based responsive tables
- Detail pages for individual hosts and routes
- Inbound overview, consumers, and recent pages
- Filter by status class (2xx/3xx/4xx/5xx) and host
- Pagination component with ellipsis for large datasets
- Auto-refresh every 2 seconds
- Node selector dropdown in cluster mode

## 0.1.0 (2026-04-xx)

### Added
- Core data pipeline: EventHandler, Collector (ETS-based), Storage (read/query layer)
- Outbound HTTP monitoring for Tesla and Finch clients
- Inbound HTTP monitoring for Phoenix endpoints
- URL redaction (sanitize query params)
- Consumer identification from Basic Auth headers
- Dashboard LiveView with Outbound overview page
- Dark theme design system with CSS custom properties
- Phoenix Router macro (`http_dashboard`) for embedding
- Asset serving via `Monitorex.Assets` plug
- Authentication/Authorization hooks with extensible Resolver behaviour
- GitHub Actions CI pipeline (compile, test, credo, dialyzer)
