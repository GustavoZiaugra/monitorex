defmodule Monitorex.Storage.ETS do
  @moduledoc """
  ETS-backed implementation of `Monitorex.Storage.Backend`.

  This is the default storage backend. It reads from and writes to the
  named ETS tables created by `Monitorex.Collector`.
  """

  @behaviour Monitorex.Storage.Backend

  alias Monitorex.Event
  alias Monitorex.Storage.Summary

  # ── Table names ──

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

  @event_tables [@outbound_recent, @inbound_recent, @outbound_slow, @inbound_slow]

  # The durations that belong to the rows of an aggregate table
  @samples %{
    @outbound_hosts => @outbound_duration_samples,
    @inbound_routes => @inbound_duration_samples
  }

  @next_timestamp :monitorex_ets_next_timestamp

  @default_limit 50

  # ── Write callbacks ──

  @impl true
  def record_event(%Event{} = event) do
    prepared = Summary.prepare(event)
    stored = %{prepared | timestamp: free_timestamp(prepared.timestamp)}

    case stored.direction do
      :outbound -> write_outbound(stored)
      :inbound -> write_inbound(stored)
    end

    :ok
  end

  @impl true
  def prune do
    max_recent = Application.get_env(:monitorex, :max_recent, 500)
    max_recent_inbound = Application.get_env(:monitorex, :max_recent_inbound, 500)
    max_slow = Application.get_env(:monitorex, :max_slow, 200)
    max_endpoints = Application.get_env(:monitorex, :max_endpoints, 2_000)
    endpoint_ttl = Application.get_env(:monitorex, :endpoint_ttl, :timer.hours(1))
    wall_now = System.system_time(:microsecond)

    trim_recent(@outbound_recent, max_recent)
    trim_recent(@inbound_recent, max_recent_inbound)
    trim_recent(@outbound_slow, max_slow)
    trim_recent(@inbound_slow, max_slow)

    prune_stale(@outbound_hosts, wall_now, endpoint_ttl)
    prune_stale(@outbound_endpoints, wall_now, endpoint_ttl)
    prune_stale(@inbound_routes, wall_now, endpoint_ttl)
    prune_stale(@inbound_consumers, wall_now, endpoint_ttl)

    trim_aggregate(@outbound_hosts, max_endpoints)
    trim_aggregate(@outbound_endpoints, max_endpoints)
    trim_aggregate(@inbound_routes, max_endpoints)
    trim_aggregate(@inbound_consumers, max_endpoints)

    trim_samples(@outbound_hosts)
    trim_samples(@inbound_routes)

    :ok
  end

  # ── Read callbacks ──

  @impl true
  def list_hosts do
    @outbound_hosts
    |> rows()
    |> Enum.map(fn {host, agg} -> Summary.host(host, agg, samples(@outbound_hosts, host)) end)
    |> Summary.sort()
  end

  @impl true
  def list_endpoints do
    @outbound_endpoints
    |> rows()
    |> Enum.map(fn {{host, path}, agg} ->
      path |> Summary.endpoint(agg) |> Map.put(:host, host)
    end)
    |> Summary.sort()
  end

  @impl true
  def list_endpoints_for_host(host) do
    entries =
      with_table(@outbound_endpoints, fn ->
        :ets.foldl(
          fn
            {{^host, path}, agg}, acc -> [Summary.endpoint(path, agg) | acc]
            _, acc -> acc
          end,
          [],
          @outbound_endpoints
        )
      end)

    Summary.sort(entries)
  end

  @impl true
  def list_recent_outbound(opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    offset = Keyword.get(opts, :offset, 0)
    status_class = Keyword.get(opts, :status_class)
    host = Keyword.get(opts, :host)

    with_table(@outbound_recent, fn ->
      @outbound_recent
      |> :ets.tab2list()
      |> Enum.reverse()
      |> Enum.filter(fn {_ts, event} ->
        passes_outbound_filter?(event, status_class, host)
      end)
      |> Enum.drop(offset)
      |> Enum.take(limit)
      |> Enum.map(fn {_ts, event} -> event end)
    end)
  end

  @impl true
  def list_routes do
    @inbound_routes
    |> rows()
    |> Enum.map(fn {key, agg} -> Summary.route(key, agg, samples(@inbound_routes, key)) end)
    |> Summary.sort()
  end

  @impl true
  def list_consumers do
    @inbound_consumers
    |> rows()
    |> Enum.map(fn {consumer, agg} -> Summary.consumer(consumer, agg) end)
    |> Summary.sort()
  end

  @impl true
  def list_recent_inbound(opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    offset = Keyword.get(opts, :offset, 0)
    status_class = Keyword.get(opts, :status_class)
    consumer = Keyword.get(opts, :consumer)
    route = Keyword.get(opts, :route)

    with_table(@inbound_recent, fn ->
      @inbound_recent
      |> :ets.tab2list()
      |> Enum.reverse()
      |> Enum.filter(fn {_ts, event} ->
        passes_inbound_filter?(event, status_class, consumer, route)
      end)
      |> Enum.drop(offset)
      |> Enum.take(limit)
      |> Enum.map(fn {_ts, event} -> event end)
    end)
  end

  @impl true
  def list_consumers_for_route(route_key) do
    @inbound_recent
    |> rows()
    |> Enum.filter(fn {_ts, event} -> event.consumer && route_matches?(event, route_key) end)
    |> Enum.reduce(%{}, fn {_ts, event}, acc ->
      Map.update(acc, event.consumer, new_consumer_agg(event), fn existing ->
        increment_consumer_agg(existing, event)
      end)
    end)
    |> Enum.map(fn {consumer, agg} -> Summary.route_consumer(consumer, agg) end)
    |> Summary.sort()
  end

  # A slow event stays in the slow table after the recent one has dropped it
  @impl true
  def get_event(timestamp) when is_integer(timestamp) do
    Enum.find_value(@event_tables, fn table ->
      case with_table(table, fn -> :ets.lookup(table, timestamp) end) do
        [{^timestamp, event}] -> event
        [] -> nil
      end
    end)
  end

  @impl true
  def count_recent_outbound(opts \\ []) do
    status_class = Keyword.get(opts, :status_class)
    host = Keyword.get(opts, :host)

    count(@outbound_recent, [status_class, host], fn event ->
      passes_outbound_filter?(event, status_class, host)
    end)
  end

  @impl true
  def count_recent_inbound(opts \\ []) do
    status_class = Keyword.get(opts, :status_class)
    consumer = Keyword.get(opts, :consumer)
    route = Keyword.get(opts, :route)

    count(@inbound_recent, [status_class, consumer, route], fn event ->
      passes_inbound_filter?(event, status_class, consumer, route)
    end)
  end

  @impl true
  def list_slow_outbound(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    with_table(@outbound_slow, fn ->
      @outbound_slow
      |> :ets.tab2list()
      |> Enum.reverse()
      |> Enum.take(limit)
      |> Enum.map(fn {_ts, event} -> event end)
    end)
  end

  @impl true
  def list_slow_inbound(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    with_table(@inbound_slow, fn ->
      @inbound_slow
      |> :ets.tab2list()
      |> Enum.reverse()
      |> Enum.take(limit)
      |> Enum.map(fn {_ts, event} -> event end)
    end)
  end

  # ── Private: write helpers ──

  defp write_outbound(event) do
    host = event.host || "unknown"
    ts = event.timestamp

    update_aggregate(@outbound_hosts, host, event)
    update_aggregate(@outbound_endpoints, {host, event.path}, event)

    :ets.insert(@outbound_recent, {ts, event})

    if event.duration_ms do
      :ets.insert(@outbound_duration_samples, {host, event.duration_ms})
    end

    if event.slow do
      :ets.insert(@outbound_slow, {ts, event})
    end
  end

  defp write_inbound(event) do
    route_key = "#{event.method}:#{event.path}"
    ts = event.timestamp

    update_aggregate(@inbound_routes, route_key, event)

    if event.consumer do
      update_aggregate(@inbound_consumers, event.consumer, event)
    end

    :ets.insert(@inbound_recent, {ts, event})

    if event.duration_ms do
      :ets.insert(@inbound_duration_samples, {route_key, event.duration_ms})
    end

    if event.slow do
      :ets.insert(@inbound_slow, {ts, event})
    end
  end

  # `get_event/1` finds events by their timestamp. Two events can happen in the same
  # microsecond, so the second one moves to the next free timestamp. The process
  # remembers it, or a burst with one timestamp would try all of them for each event.
  defp free_timestamp(timestamp) do
    first =
      case Process.get(@next_timestamp) do
        {^timestamp, next} -> next
        _ -> timestamp
      end

    free = first |> Stream.iterate(&(&1 + 1)) |> Enum.find(&free_timestamp?/1)
    if free != timestamp, do: Process.put(@next_timestamp, {timestamp, free + 1})
    free
  end

  defp free_timestamp?(timestamp) do
    not Enum.any?(@event_tables, fn table ->
      :ets.whereis(table) != :undefined and :ets.member(table, timestamp)
    end)
  end

  defp update_aggregate(table, key, event) do
    case :ets.lookup(table, key) do
      [{^key, agg}] ->
        :ets.insert(table, {key, increment_aggregate(agg, event)})

      [] ->
        :ets.insert(table, {key, new_aggregate(event)})
    end
  end

  defp new_aggregate(event) do
    %{
      requests: 1,
      errors: if(Event.error?(event), do: 1, else: 0),
      total_duration: event.duration_ms || 0.0,
      last_seen: System.system_time(:microsecond)
    }
  end

  defp increment_aggregate(agg, event) do
    %{
      agg
      | requests: agg.requests + 1,
        errors: agg.errors + if(Event.error?(event), do: 1, else: 0),
        total_duration: agg.total_duration + (event.duration_ms || 0.0),
        last_seen: System.system_time(:microsecond)
    }
  end

  # ── Private: prune helpers ──

  defp trim_recent(table, max) do
    count = :ets.info(table, :size)

    if is_integer(count) and count > max do
      to_delete = count - max

      first_keys =
        :ets.foldl(
          fn
            {key, _}, acc when length(acc) < to_delete -> [key | acc]
            _, acc -> acc
          end,
          [],
          table
        )

      Enum.each(first_keys, &:ets.delete(table, &1))
    end
  end

  defp trim_aggregate(table, max) do
    count = :ets.info(table, :size)

    if is_integer(count) and count > max do
      to_delete = count - max

      entries =
        :ets.foldl(
          fn {key, agg}, acc -> [{key, Map.get(agg, :last_seen, 0)} | acc] end,
          [],
          table
        )

      entries
      |> Enum.sort_by(fn {_key, ts} -> ts end, :asc)
      |> Enum.take(to_delete)
      |> Enum.each(fn {key, _ts} -> delete_aggregate(table, key) end)
    end
  end

  defp prune_stale(table, wall_now, ttl_ms) do
    case :ets.info(table) do
      :undefined ->
        :ok

      _ ->
        to_delete =
          :ets.foldl(
            fn {key, agg}, acc ->
              elapsed_ms = div(wall_now - agg.last_seen, 1000)
              if elapsed_ms > ttl_ms, do: [key | acc], else: acc
            end,
            [],
            table
          )

        Enum.each(to_delete, &delete_aggregate(table, &1))
    end
  end

  defp delete_aggregate(table, key) do
    :ets.delete(table, key)
    if samples = @samples[table], do: :ets.delete(samples, key)
  end

  # The newest samples stay, so that percentiles survive the cleanup
  defp trim_samples(table) do
    for {key, agg} <- rows(table) do
      samples = samples(table, key)
      excess = length(samples) - Summary.max_samples()

      if excess > 0 do
        # For readers that come before the samples are inserted again
        :ets.insert(table, {key, Map.merge(agg, Summary.percentiles(agg, samples))})
        :ets.delete(@samples[table], key)
        :ets.insert(@samples[table], samples |> Enum.drop(excess) |> Enum.map(&{key, &1}))
      end
    end
  end

  # ── Private: read helpers ──

  defp rows(table), do: with_table(table, fn -> :ets.tab2list(table) end)

  # In the order of recording
  defp samples(table, key) do
    samples = @samples[table]
    with_table(samples, fn -> samples |> :ets.lookup(key) |> Enum.map(&elem(&1, 1)) end)
  end

  defp count(table, filters, passes?) do
    if Enum.all?(filters, &is_nil/1) do
      # nil if the table does not exist
      with size when not is_integer(size) <- :ets.info(table, :size), do: 0
    else
      table |> rows() |> Enum.count(fn {_ts, event} -> passes?.(event) end)
    end
  end

  defp with_table(table_name, fun) do
    case :ets.info(table_name) do
      :undefined -> []
      _ -> fun.()
    end
  end

  defp passes_outbound_filter?(event, status_class, host) do
    (is_nil(status_class) || event.status_class == status_class) &&
      (is_nil(host) || event.host == host)
  end

  defp passes_inbound_filter?(event, status_class, consumer, route) do
    (is_nil(status_class) || event.status_class == status_class) &&
      (is_nil(consumer) || event.consumer == consumer) &&
      (is_nil(route) || route_matches?(event, route))
  end

  defp route_matches?(event, route_key) do
    "#{event.method}:#{event.path}" == route_key
  end

  defp new_consumer_agg(event) do
    %{
      requests: 1,
      errors: if(Event.error?(event), do: 1, else: 0),
      total_duration: event.duration_ms || 0.0,
      last_seen: event.timestamp || 0
    }
  end

  defp increment_consumer_agg(agg, event) do
    %{
      agg
      | requests: agg.requests + 1,
        errors: agg.errors + if(Event.error?(event), do: 1, else: 0),
        total_duration: agg.total_duration + (event.duration_ms || 0.0),
        last_seen: max(agg.last_seen, event.timestamp || 0)
    }
  end
end
