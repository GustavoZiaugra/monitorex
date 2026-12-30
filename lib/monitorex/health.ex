defmodule Monitorex.Health do
  @moduledoc """
  Health check module for Monitorex.

  Gathers Collector status, ETS table sizes, event throughput, and
  overall health of the monitoring pipeline.  Designed for load balancer
  probes, Kubernetes liveness checks, and operational dashboards.

  ## Status

    * `:healthy` — the Collector runs and keeps up
    * `:degraded` — more than 1,000 messages wait in its queue, or the storage backend
      failed the last time it was used, so events are being lost
    * `:unhealthy` — the Collector does not run, or more than 10,000 messages wait

  ## Usage

      iex> Monitorex.Health.check()
      %{status: :healthy, uptime_seconds: 42, ets_table_sizes: %{}, ...}
  """

  alias Monitorex.Storage

  @tables ~w(monitorex_outbound_hosts monitorex_outbound_endpoints
             monitorex_outbound_recent monitorex_outbound_duration_samples
             monitorex_inbound_routes monitorex_inbound_consumers
             monitorex_inbound_recent monitorex_inbound_duration_samples
             monitorex_slow_outbound monitorex_slow_inbound
             monitorex_dedup)a

  @doc """
  Returns a map of Collector health statistics.

  The `:status` field is one of `:healthy`, `:degraded`, or `:unhealthy`.
  `:stored_events` counts the events of the configured storage backend. The ETS
  tables stay empty with any other backend than `Monitorex.Storage.ETS`.
  `:storage_ok` is `false` while the backend cannot store events, for example because
  the SQLite database cannot be opened or is locked. The log has the reason.
  """
  def check do
    {collector_alive, msg_queue, uptime, storage_ok} = collector_info()

    ets_sizes = ets_table_sizes()
    status = compute_status(collector_alive, msg_queue, storage_ok)

    %{
      status: status,
      collector_alive: collector_alive,
      message_queue_len: msg_queue,
      uptime_seconds: uptime,
      ets_table_sizes: ets_sizes,
      total_ets_memory_words: total_ets_memory(ets_sizes),
      storage_backend: inspect(Storage.backend()),
      storage_ok: storage_ok,
      stored_events: %{
        outbound: Storage.count_recent_outbound(),
        inbound: Storage.count_recent_inbound()
      },
      checked_at: System.system_time(:second)
    }
  end

  @doc false
  def ets_table_sizes do
    Map.new(@tables, fn table ->
      size =
        case :ets.info(table, :size) do
          n when is_integer(n) -> n
          _ -> 0
        end

      {table, size}
    end)
  end

  # `Process.info/2` answers while the Collector is busy. A call would wait for its
  # queue, so the check would fail exactly when the queue is the problem.
  defp collector_info do
    with pid when is_pid(pid) <- Process.whereis(Monitorex.Collector),
         [message_queue_len: queue, dictionary: dictionary] <-
           Process.info(pid, [:message_queue_len, :dictionary]) do
      now = System.monotonic_time(:second)
      uptime = now - Keyword.get(dictionary, :monitorex_started_at, now)
      {true, queue, uptime, Keyword.get(dictionary, :monitorex_storage_ok, true)}
    else
      nil -> {false, 0, 0, false}
    end
  end

  defp compute_status(false, _msg_queue, _storage_ok), do: :unhealthy
  defp compute_status(true, msg_queue, _storage_ok) when msg_queue > 10_000, do: :unhealthy
  defp compute_status(true, msg_queue, _storage_ok) when msg_queue > 1_000, do: :degraded
  defp compute_status(true, _msg_queue, false), do: :degraded
  defp compute_status(true, _msg_queue, true), do: :healthy

  defp total_ets_memory(_ets) do
    Enum.reduce(@tables, 0, fn table, acc ->
      case :ets.info(table, :memory) do
        n when is_integer(n) -> acc + n
        _ -> acc
      end
    end)
  end
end
