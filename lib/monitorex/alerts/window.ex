defmodule Monitorex.Alerts.Window do
  @moduledoc false
  # Recent outbound traffic per host, for the alert rules.
  #
  # The storage backends keep totals since the first request and a buffer of a few
  # hundred events, so neither can tell the error rate of the last five minutes.
  # This module counts requests in buckets of a few seconds. `Monitorex.Collector`
  # records each event here, whatever the storage backend is.

  alias Monitorex.Event

  # {host, last_seen}, in seconds
  @hosts :monitorex_alert_hosts
  # {{bucket, host}, requests, errors, total duration in microseconds}
  @counts :monitorex_alert_counts
  # {{bucket, host, rounded duration in microseconds}, requests}
  @durations :monitorex_alert_durations

  @bucket_seconds 5

  # The p99 of a few requests is only the slowest of them
  @min_requests_for_p99 10

  @doc "Creates the tables. The calling process owns them."
  def create_tables do
    for table <- [@hosts, @counts, @durations], :ets.whereis(table) == :undefined do
      :ets.new(table, [:public, :named_table, :set, write_concurrency: true])
    end

    :ok
  end

  @doc "Counts an outbound event. Does nothing when the tables do not exist."
  def record(event, now \\ System.system_time(:second))

  def record(%Event{direction: :outbound} = event, now) do
    host = event.host || "unknown"
    bucket = div(now, @bucket_seconds)
    errors = if Event.error?(event), do: 1, else: 0
    duration_us = round((event.duration_ms || 0) * 1000)
    counts = {bucket, host}

    :ets.insert(@hosts, {host, now})

    :ets.update_counter(
      @counts,
      counts,
      [{2, 1}, {3, errors}, {4, duration_us}],
      {counts, 0, 0, 0}
    )

    if event.duration_ms do
      duration = {bucket, host, round_duration(duration_us)}
      :ets.update_counter(@durations, duration, 1, {duration, 0})
    end

    :ok
  rescue
    # The owner of the tables is restarting
    ArgumentError -> :ok
  end

  def record(%Event{}, _now), do: :ok

  @doc """
  Returns the value of a metric for each host, over the last `window` seconds.

  Hosts without a value, such as the latency of a host without requests or the p99 of
  fewer than ten requests, are left out.
  """
  def values(metric, window, now) do
    first = div(now - window, @bucket_seconds)

    case metric do
      :error_rate ->
        for {host, requests, errors, _us} <- counts(first), do: {host, errors / requests}

      :avg_latency_ms ->
        for {host, requests, _errors, us} <- counts(first), do: {host, us / requests / 1000}

      :requests_per_min ->
        # The first bucket is a part of the measured time, even if the window starts in
        # the middle of it
        minutes = (now - first * @bucket_seconds) / 60
        requests = for {host, requests, _errors, _us} <- counts(first), do: {host, requests}
        silent = for {host, _last_seen} <- hosts(), do: {host, 0}
        for {host, count} <- Map.new(silent ++ requests), do: {host, count / minutes}

      :p99_latency_ms ->
        for {host, durations} <- durations(first),
            requests(durations) >= @min_requests_for_p99,
            do: {host, percentile(durations, 0.99) / 1000}
    end
  end

  @doc "Returns the known hosts with the time of their last request, in seconds."
  def hosts, do: with_table(@hosts, &:ets.tab2list/1)

  @doc """
  Removes what no rule with a window of up to `window` seconds needs.

  A silent host is remembered for the time of `:endpoint_ttl` after that window.
  """
  def prune(window, now) do
    first = div(now - window, @bucket_seconds)
    ttl = div(Application.get_env(:monitorex, :endpoint_ttl, :timer.hours(1)), 1000)

    delete(@counts, [{{{:"$1", :_}, :_, :_, :_}, [{:<, :"$1", first}], [true]}])
    delete(@durations, [{{{:"$1", :_, :_}, :_}, [{:<, :"$1", first}], [true]}])
    delete(@hosts, [{{:_, :"$1"}, [{:<, :"$1", now - window - ttl}], [true]}])

    hosts = hosts()
    excess = length(hosts) - Application.get_env(:monitorex, :max_endpoints, 2_000)

    if excess > 0 do
      hosts
      |> Enum.sort_by(fn {_host, last_seen} -> last_seen end)
      |> Enum.take(excess)
      |> Enum.each(fn {host, _last_seen} -> :ets.delete(@hosts, host) end)
    end

    :ok
  end

  # ── Reading ──

  defp counts(first) do
    spec = [
      {{{:"$1", :"$2"}, :"$3", :"$4", :"$5"}, [{:>=, :"$1", first}],
       [{{:"$2", :"$3", :"$4", :"$5"}}]}
    ]

    @counts
    |> with_table(&:ets.select(&1, spec))
    |> Enum.reduce(%{}, fn {host, requests, errors, us}, acc ->
      Map.update(acc, host, {requests, errors, us}, fn {r, e, u} ->
        {r + requests, e + errors, u + us}
      end)
    end)
    |> Enum.map(fn {host, {requests, errors, us}} -> {host, requests, errors, us} end)
  end

  defp durations(first) do
    spec = [
      {{{:"$1", :"$2", :"$3"}, :"$4"}, [{:>=, :"$1", first}], [{{:"$2", {{:"$3", :"$4"}}}}]}
    ]

    @durations
    |> with_table(&:ets.select(&1, spec))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp requests(durations), do: durations |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  defp percentile(durations, quantile) do
    rank = ceil(requests(durations) * quantile)

    durations
    |> Enum.sort()
    |> Enum.reduce_while(0, fn {duration, count}, seen ->
      if seen + count >= rank, do: {:halt, {duration}}, else: {:cont, seen + count}
    end)
    |> elem(0)
  end

  # Rounds to one of about 160 values per power of ten, so that a busy host needs a
  # limited number of rows. The error is at most 1%, and round numbers stay exact.
  defp round_duration(us) when us < 100, do: max(us, 0)

  defp round_duration(us) do
    scale = Integer.pow(10, length(Integer.digits(us)) - 3)

    step =
      cond do
        us < 200 * scale -> 2 * scale
        us < 500 * scale -> 5 * scale
        true -> 10 * scale
      end

    round(us / step) * step
  end

  defp delete(table, spec), do: with_table(table, &:ets.select_delete(&1, spec))

  defp with_table(table, fun) do
    if :ets.whereis(table) == :undefined, do: [], else: fun.(table)
  end
end
