defmodule Monitorex.Health do
  @moduledoc """
  Health check module for Monitorex.

  Gathers Collector status, ETS table sizes, event throughput, and
  overall health of the monitoring pipeline.  Designed for load balancer
  probes, Kubernetes liveness checks, and operational dashboards.

  ## Usage

      iex> Monitorex.Health.check()
      %{status: :healthy, uptime: ..., ets_table_sizes: %{}, ...}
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
  """
  def check do
    collector = Process.whereis(Monitorex.Collector)
    {msg_queue, uptime} = collector_figures(collector)
    collector_alive = collector != nil

    ets_sizes = ets_table_sizes()
    status = compute_status(collector_alive, msg_queue, ets_sizes)

    %{
      status: status,
      collector_alive: collector_alive,
      message_queue_len: msg_queue,
      uptime_seconds: uptime,
      ets_table_sizes: ets_sizes,
      total_ets_memory_words: total_ets_memory(ets_sizes),
      storage_backend: inspect(Storage.backend()),
      stored_events: %{
        outbound: Storage.count_recent_outbound(),
        inbound: Storage.count_recent_inbound()
      },
      checked_at: System.system_time(:second)
    }
  end

  # This must not send a message to the Collector, which would time out exactly when
  # its queue is long.
  defp collector_figures(collector) do
    case collector && Process.info(collector, [:message_queue_len, :dictionary]) do
      nil ->
        {0, 0}

      [message_queue_len: length, dictionary: dictionary] ->
        now = System.monotonic_time()
        started_at = Keyword.get(dictionary, :monitorex_started_at, now)
        {length, System.convert_time_unit(now - started_at, :native, :second)}
    end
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

  defp compute_status(true, msg_queue, _ets) when msg_queue > 10_000, do: :unhealthy
  defp compute_status(true, msg_queue, _ets) when msg_queue > 1_000, do: :degraded

  defp compute_status(true, _msg_queue, ets) do
    outbound_recent = Map.get(ets, :monitorex_outbound_recent, 0)
    inbound_recent = Map.get(ets, :monitorex_inbound_recent, 0)
    max_recent = Application.get_env(:monitorex, :max_recent, 500)

    if outbound_recent > max_recent * 0.9 or inbound_recent > max_recent * 0.9 do
      :degraded
    else
      :healthy
    end
  end

  defp compute_status(false, _msg_queue, _ets), do: :unhealthy

  defp total_ets_memory(_ets) do
    Enum.reduce(@tables, 0, fn table, acc ->
      case :ets.info(table, :memory) do
        n when is_integer(n) -> acc + n
        _ -> acc
      end
    end)
  end
end
