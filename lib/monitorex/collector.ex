# Collector orchestrates telemetry and storage; aliases are all required.
# credo:disable-for-next-line Credo.Check.Refactor.ModuleDependencies
defmodule Monitorex.Collector do
  @moduledoc """
  GenServer that owns ETS tables, attaches telemetry handlers, and runs
  periodic maintenance for the Monitorex monitoring system.

  Event data is written through the configured storage backend
  (`Monitorex.Storage.Backend`).  By default this is `Monitorex.Storage.ETS`,
  which writes to the ETS tables created here.

  A backend that fails does not stop the Collector: the event is dropped and a
  warning is logged.
  """

  use GenServer

  require Logger

  alias Monitorex.Alerts
  alias Monitorex.Alerts.Window
  alias Monitorex.Collector.Handlers
  alias Monitorex.Event
  alias Monitorex.Storage
  alias Monitorex.Storage.Failures
  alias Monitorex.UrlNormalizer

  # ── ETS table names ──

  @outbound_hosts :monitorex_outbound_hosts
  @outbound_endpoints :monitorex_outbound_endpoints
  @outbound_recent :monitorex_outbound_recent
  @outbound_duration_samples :monitorex_outbound_duration_samples

  @inbound_routes :monitorex_inbound_routes
  @inbound_consumers :monitorex_inbound_consumers
  @inbound_recent :monitorex_inbound_recent
  @inbound_duration_samples :monitorex_inbound_duration_samples

  @outbound_slow :monitorex_slow_outbound
  @inbound_slow :monitorex_slow_inbound

  @dedup :monitorex_dedup

  @default_cleanup_interval 5_000
  @default_health_check_interval 30_000
  @default_dedup_ttl_seconds 60
  @default_sources [:tesla, :finch, :req, :phoenix]

  # ── Public API ──

  @doc """
  Starts the Collector GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Handles a telemetry event by writing it through the storage backend.
  Called by telemetry handlers.
  """
  def handle_event(%Event{} = event, pid \\ __MODULE__) do
    GenServer.cast(pid, {:handle_event, event})
  end

  # ── Callbacks ──

  @impl true
  def init(_opts) do
    # For `Monitorex.Health`, which must not wait until the Collector is idle
    Process.put(:monitorex_started_at, System.monotonic_time(:second))
    warn_on_unavailable_backend()

    tables = create_tables()
    sources = Application.get_env(:monitorex, :sources, @default_sources)
    warn_on_misconfigured_sources(sources)
    attach_telemetry_handlers(sources)

    schedule_cleanup()
    schedule_health_check()

    {:ok, Map.merge(tables, %{sources: sources, endpoints: %{}})}
  end

  @impl true
  def handle_cast({:handle_event, event}, state) do
    {event, state} = event |> Event.sanitize() |> truncate_bodies() |> limit_endpoints(state)

    if new_event?(event, state.dedup) do
      with_storage(:record_event, fn backend -> backend.record_event(event) end)
      Window.record(event)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    perform_cleanup(state)
    schedule_cleanup()
    {:noreply, %{state | endpoints: UrlNormalizer.forget_paths(state.endpoints)}}
  end

  @impl true
  def handle_info(:health_check, state) do
    verify_handlers(state)
    schedule_health_check()
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    for {name, _event, _handler} <- telemetry_handlers(state.sources),
        do: :telemetry.detach({Monitorex.Collector, name})

    tables = [
      :monitorex_outbound_hosts,
      :monitorex_outbound_endpoints,
      :monitorex_outbound_recent,
      :monitorex_outbound_duration_samples,
      :monitorex_inbound_routes,
      :monitorex_inbound_consumers,
      :monitorex_inbound_recent,
      :monitorex_inbound_duration_samples,
      :monitorex_slow_outbound,
      :monitorex_slow_inbound
    ]

    # Add dedup table if it was created
    dedup_tables = if state.dedup, do: [state.dedup], else: []

    Enum.each(tables ++ dedup_tables, fn table when is_atom(table) ->
      try do
        :ets.delete(table)
      rescue
        _ -> :ok
      end
    end)

    :ok
  end

  # ── Storage ──

  # The supervisor gives up after a few crashes, and then the application stops, and
  # with it the node in a release.
  defp with_storage(action, fun) do
    failures = Failures.count()
    call_storage(action, fun)
    # For `Monitorex.Health`. The SQLite backend reports its failures itself
    Process.put(:monitorex_storage_ok, Failures.count() == failures)
    :ok
  end

  defp call_storage(action, fun) do
    fun.(Storage.backend())
  rescue
    exception -> Failures.warn(action, "#{action} failed: #{Exception.message(exception)}")
  catch
    kind, reason -> Failures.warn(action, "#{action} failed: #{inspect({kind, reason})}")
  end

  defp warn_on_unavailable_backend do
    configured = Storage.configured_backend()

    if Storage.backend() != configured do
      Logger.warning(
        "Monitorex: the storage backend #{inspect(configured)} is not available, so data is " <>
          "kept in memory (ETS). Monitorex.Storage.SQLite needs {:exqlite, \"~> 0.29\"} in " <>
          "the dependencies of your application."
      )
    end
  end

  # With Tesla on Finch, both report the same outbound request
  defp new_event?(%Event{direction: :outbound, dedup_key: key}, dedup)
       when not is_nil(key) and not is_nil(dedup),
       do: :ets.insert_new(dedup, {key, System.monotonic_time()})

  defp new_event?(_event, _dedup), do: true

  defp prune_dedup(dedup) do
    if dedup && :ets.whereis(dedup) != :undefined, do: prune_dedup_table(dedup)
  end

  defp prune_dedup_table(dedup) do
    ttl = Application.get_env(:monitorex, :dedup_ttl, @default_dedup_ttl_seconds)
    oldest = System.monotonic_time() - System.convert_time_unit(ttl, :second, :native)
    :ets.select_delete(dedup, [{{:_, :"$1"}, [{:<, :"$1", oldest}], [true]}])
  end

  # ── Table creation ──

  defp create_tables do
    :ets.new(@outbound_hosts, [:public, :named_table, :set, read_concurrency: true])
    :ets.new(@outbound_endpoints, [:public, :named_table, :set, read_concurrency: true])
    :ets.new(@outbound_recent, [:public, :named_table, :ordered_set, read_concurrency: true])
    :ets.new(@outbound_duration_samples, samples_table_options())

    :ets.new(@inbound_routes, [:public, :named_table, :set, read_concurrency: true])
    :ets.new(@inbound_consumers, [:public, :named_table, :set, read_concurrency: true])
    :ets.new(@inbound_recent, [:public, :named_table, :ordered_set, read_concurrency: true])
    :ets.new(@inbound_duration_samples, samples_table_options())

    # Slow request tables (separate from recent — longer retention)
    :ets.new(@outbound_slow, [:public, :named_table, :ordered_set, read_concurrency: true])
    :ets.new(@inbound_slow, [:public, :named_table, :ordered_set, read_concurrency: true])

    clients = Application.get_env(:monitorex, :clients, [])

    dedup_table =
      if :tesla in clients and :finch in clients do
        :ets.new(@dedup, [:public, :named_table, :set, read_concurrency: true])
        @dedup
      end

    %{
      outbound_hosts: @outbound_hosts,
      outbound_endpoints: @outbound_endpoints,
      outbound_recent: @outbound_recent,
      outbound_duration_samples: @outbound_duration_samples,
      inbound_routes: @inbound_routes,
      inbound_consumers: @inbound_consumers,
      inbound_recent: @inbound_recent,
      inbound_duration_samples: @inbound_duration_samples,
      outbound_slow: @outbound_slow,
      inbound_slow: @inbound_slow,
      dedup: dedup_table
    }
  end

  # Not a :bag, which would keep only one of several requests with the same duration
  defp samples_table_options,
    do: [:public, :named_table, :duplicate_bag, read_concurrency: true]

  # ── Telemetry attachment ──

  # Req 0.5.x removed built-in telemetry; the [:req, :request, :pipeline, :stop]
  # events are only produced by the legacy req_telemetry package, which pins
  # Req 0.5. Prefer the :finch source (Req runs on Finch). If :req is configured
  # without req_telemetry, the handler never fires — warn so users aren't
  # surprised by missing outbound data.
  @doc false
  def warn_on_misconfigured_sources(sources),
    do: warn_on_misconfigured_sources(sources, req_telemetry_loaded?())

  @doc false
  def warn_on_misconfigured_sources(sources, req_telemetry_loaded?) do
    if :req in sources and not req_telemetry_loaded? do
      Logger.warning("""
      Monitorex: the :req source is enabled but the req_telemetry application is not loaded.
      Req 0.5+ removed built-in telemetry, and req_telemetry pins Req 0.5, which has
      known security advisories.

      Use the :finch source instead: Req runs on Finch, so :finch captures Req traffic
      with full request details. See https://hex.pm/packages/monitorex for source
      configuration.
      """)
    end

    :ok
  end

  defp req_telemetry_loaded?, do: Code.ensure_loaded?(ReqTelemetry)

  defp attach_telemetry_handlers(sources) do
    # Handlers that are attached already are left alone
    for {name, event, handler} <- telemetry_handlers(sources),
        do: :telemetry.attach({Monitorex.Collector, name}, event, handler, nil)

    :ok
  end

  defp telemetry_handlers(sources) do
    Enum.flat_map([:tesla, :finch, :req, :phoenix], fn source ->
      if source in sources, do: source_handlers(source), else: []
    end)
  end

  defp source_handlers(:tesla) do
    [
      {:tesla_start, [:tesla, :request, :start], &Handlers.tesla_start/4},
      {:tesla, [:tesla, :request, :stop], &Handlers.tesla/4},
      {:tesla_exception, [:tesla, :request, :exception], &Handlers.tesla/4}
    ]
  end

  defp source_handlers(:finch) do
    [
      {:finch, [:finch, :request, :stop], &Handlers.finch/4},
      {:finch_exception, [:finch, :request, :exception], &Handlers.finch/4},
      {:finch_start, [:finch, :request, :start], &Handlers.finch_start/4},
      {:finch_recv, [:finch, :recv, :stop], &Handlers.finch_recv/4},
      {:finch_recv_exception, [:finch, :recv, :exception], &Handlers.finch_recv/4},
      {:finch_phase, [:finch, :queue, :start], &Handlers.finch_phase/4}
    ]
  end

  defp source_handlers(:req) do
    [
      {:req, [:req, :request, :pipeline, :stop], &Handlers.req/4},
      {:req_exception, [:req, :request, :pipeline, :error], &Handlers.req/4}
    ]
  end

  defp source_handlers(:phoenix) do
    [
      {:phoenix_start, [:phoenix, :router_dispatch, :start], &Handlers.phoenix_start/4},
      {:phoenix, [:phoenix, :router_dispatch, :stop], &Handlers.phoenix/4},
      {:phoenix_exception, [:phoenix, :router_dispatch, :exception], &Handlers.phoenix/4}
    ]
  end

  defp limit_endpoints(%Event{direction: :outbound} = event, state) do
    {path, endpoints} = UrlNormalizer.cap_path(state.endpoints, event.host, event.path)
    {%{event | path: path}, %{state | endpoints: endpoints}}
  end

  defp limit_endpoints(event, state), do: {event, state}

  defp truncate_bodies(event) do
    max = Application.get_env(:monitorex, :max_body_bytes, 10_000)

    %{
      event
      | request_body: Event.truncate_body(event.request_body, max),
        response_body: Event.truncate_body(event.response_body, max)
    }
  end

  defp schedule_cleanup do
    interval = Application.get_env(:monitorex, :cleanup_interval_ms, @default_cleanup_interval)
    Process.send_after(self(), :cleanup, interval)
  end

  defp schedule_health_check do
    interval =
      Application.get_env(:monitorex, :health_check_interval_ms, @default_health_check_interval)

    Process.send_after(self(), :health_check, interval)
  end

  # ── Cleanup ──

  defp perform_cleanup(state) do
    with_storage(:prune, fn backend -> backend.prune() end)
    prune_dedup(state.dedup)

    evaluate_alerts()
  end

  # A failure here must not stop the Collector, because its tables would be lost
  defp evaluate_alerts do
    Alerts.evaluate()
  catch
    kind, reason ->
      Failures.warn(:alerts, "alert evaluation failed: " <> Exception.format_banner(kind, reason))
  end

  # ── Health check ──

  defp verify_handlers(state), do: attach_telemetry_handlers(state.sources)
end
