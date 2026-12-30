defmodule Monitorex.Storage.Summary do
  @moduledoc false
  # What the storage backends must do in the same way: which events they store, and
  # what the entries of their lists look like.

  alias Monitorex.Event

  # Enough for a p99. ETS and SQLite keep this many per host and per route.
  @max_samples 200

  @spec max_samples() :: pos_integer()
  def max_samples, do: @max_samples

  @doc """
  Returns the event as it is stored.
  """
  @spec prepare(event :: struct()) :: struct()
  def prepare(%Event{} = event) do
    max = Application.get_env(:monitorex, :max_body_bytes, 10_000)

    %{
      event
      | timestamp: event.timestamp || System.system_time(:microsecond),
        method: event.method && Event.normalize_method(event.method),
        request_body: Event.truncate_body(event.request_body, max),
        response_body: Event.truncate_body(event.response_body, max)
    }
  end

  @spec host(String.t(), map(), [number()]) :: map()
  def host(host, agg, samples) do
    agg
    |> counts()
    |> Map.merge(%{host: host, client: agg[:client], error_rate: error_rate(agg)})
    |> Map.merge(percentiles(agg, samples))
  end

  @spec endpoint(String.t() | nil, map()) :: map()
  def endpoint(path, agg), do: agg |> counts() |> Map.put(:path, path)

  @spec route(String.t(), map(), [number()]) :: map()
  def route(route_key, agg, samples) do
    [method, path] = String.split(route_key, ":", parts: 2)

    agg
    |> counts()
    |> Map.merge(%{method: method, path: path, error_rate: error_rate(agg)})
    |> Map.merge(percentiles(agg, samples))
  end

  @spec consumer(String.t(), map()) :: map()
  def consumer(consumer, agg) do
    agg |> counts() |> Map.delete(:avg_latency) |> Map.put(:consumer, consumer)
  end

  @spec route_consumer(String.t(), map()) :: map()
  def route_consumer(consumer, agg), do: agg |> counts() |> Map.put(:consumer, consumer)

  @doc """
  Sorts entries by requests, and by name where these are equal.
  """
  @spec sort([map()]) :: [map()]
  def sort(entries) do
    Enum.sort_by(entries, &{-&1.requests, &1[:host], &1[:method], &1[:path], &1[:consumer]})
  end

  @doc """
  Returns p50, p95 and p99 of the samples, which are in the order of recording.
  """
  @spec percentiles(map(), [number()]) :: %{p50: term(), p95: term(), p99: term()}
  def percentiles(agg, []), do: %{p50: agg[:p50], p95: agg[:p95], p99: agg[:p99]}

  def percentiles(_agg, samples) do
    sorted = samples |> Enum.take(-@max_samples) |> Enum.sort()
    count = length(sorted)

    %{
      p50: percentile(sorted, count, 50),
      p95: percentile(sorted, count, 95),
      p99: percentile(sorted, count, 99)
    }
  end

  defp percentile(sorted, count, p) do
    Enum.at(sorted, max(1, round(count * p / 100)) - 1)
  end

  defp counts(agg) do
    requests = agg.requests || 0
    total_duration = agg.total_duration || 0.0

    %{
      requests: requests,
      errors: agg.errors || 0,
      total_duration: total_duration,
      avg_latency: if(requests > 0, do: total_duration / requests, else: 0.0),
      last_seen: agg.last_seen
    }
  end

  defp error_rate(%{requests: requests, errors: errors})
       when is_integer(requests) and requests > 0,
       do: (errors || 0) / requests

  defp error_rate(_agg), do: 0.0
end
