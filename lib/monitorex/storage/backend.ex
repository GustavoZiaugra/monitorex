defmodule Monitorex.Storage.Backend do
  @moduledoc """
  Behaviour for Monitorex storage backends.

  Implementations handle both writing telemetry events and reading/querying
  stored data. The Collector writes events through the backend; the Storage
  module reads through it.

  ## Configuring the backend

      config :monitorex, :storage_backend, Monitorex.Storage.ETS

  Or for SQLite:

      config :monitorex, :storage_backend, Monitorex.Storage.SQLite
      config :monitorex, :sqlite_path, "/var/lib/monitorex/data.db"

  ## Filters

  The functions that list or count recent events receive the filters that
  `Monitorex.Storage.list_recent_outbound/1` and
  `Monitorex.Storage.list_recent_inbound/1` describe. A backend must apply all of
  them, and before `:offset` and `:limit`.
  """

  alias Monitorex.Event

  # ── Write callbacks ──

  @doc """
  Record a single telemetry event.

  The Collector calls this for one event at a time.
  """
  @callback record_event(Event.t()) :: :ok

  @doc "Prune old data (called during Collector cleanup cycle)."
  @callback prune() :: :ok

  # ── Read callbacks ──

  @doc """
  List all host aggregates, sorted by requests descending.

  Alert rules and the Prometheus metrics read these, so each needs `:host`,
  `:requests`, `:errors`, `:total_duration`, `:last_seen` (in microseconds), and
  `:p50`, `:p95` and `:p99` (in milliseconds, or `nil`).
  """
  @callback list_hosts() :: [map()]

  @doc "List endpoint aggregates for a given host."
  @callback list_endpoints_for_host(String.t()) :: [map()]

  @doc """
  List the endpoint aggregates of all hosts, each with its `:host`.

  Optional. Without it, `list_endpoints_for_host/1` is called for each host.
  """
  @callback list_endpoints() :: [map()]

  @doc "List recent outbound events with optional filtering."
  @callback list_recent_outbound(keyword()) :: [Event.t()]

  @doc "List route aggregates, sorted by requests descending."
  @callback list_routes() :: [map()]

  @doc "List consumer aggregates, sorted by requests descending."
  @callback list_consumers() :: [map()]

  @doc "List recent inbound events with optional filtering."
  @callback list_recent_inbound(keyword()) :: [Event.t()]

  @doc "List consumer breakdown for a route key."
  @callback list_consumers_for_route(String.t()) :: [map()]

  @doc """
  Fetch a specific event by the `:timestamp` that the lists return.

  Two events can happen in the same microsecond, so a backend has to change the
  timestamp of one of them.
  """
  @callback get_event(integer()) :: Event.t() | nil

  @doc "Count recent outbound events matching filters."
  @callback count_recent_outbound(keyword()) :: non_neg_integer()

  @doc "Count recent inbound events matching filters."
  @callback count_recent_inbound(keyword()) :: non_neg_integer()

  @doc "List slow outbound events."
  @callback list_slow_outbound(keyword()) :: [Event.t()]

  @doc "List slow inbound events."
  @callback list_slow_inbound(keyword()) :: [Event.t()]

  @optional_callbacks list_endpoints: 0
end
