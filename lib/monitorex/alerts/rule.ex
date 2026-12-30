defmodule Monitorex.Alerts.Rule do
  @moduledoc false
  # Checks a rule of the configuration and fills in the defaults, so that the
  # evaluation can rely on every key. See `Monitorex.Alerts` for the format.

  @metrics [:error_rate, :avg_latency_ms, :p99_latency_ms, :requests_per_min, :host_down]
  @default_window_seconds 300

  @doc """
  Returns `{:ok, rule}` with all keys, or `{:error, reason}`.

  `:notifiers` is `nil` when the rule does not have any of its own.
  """
  def normalize(%{} = rule) do
    rule = %{
      name: name(rule),
      metric: metric(rule),
      op: rule[:op] || :gt,
      threshold: rule[:threshold],
      window_seconds: rule[:window_seconds] || @default_window_seconds,
      min_interval_seconds: rule[:min_interval_seconds] || default_min_interval(),
      notifiers: rule[:notifiers]
    }

    case problem(rule) do
      nil -> {:ok, finish(rule)}
      reason -> {:error, reason}
    end
  end

  def normalize(_other), do: {:error, "it is not a map"}

  @doc """
  The name of a rule as a string, which is how alerts show it.

  A rule without a name gets the name of its metric.
  """
  def name(%{} = rule), do: name(rule[:name] || metric(rule))
  def name(name) when is_binary(name), do: name
  def name(name) when is_atom(name), do: Atom.to_string(name)
  def name(other), do: inspect(other)

  defp metric(rule) do
    case rule[:metric] || rule[:condition] do
      :high_latency -> :avg_latency_ms
      metric -> metric
    end
  end

  defp default_min_interval do
    Application.get_env(:monitorex, :alert_min_interval_seconds, 300)
  end

  defp problem(rule) do
    cond do
      rule.metric not in @metrics ->
        "unknown metric #{inspect(rule.metric)}, expected one of #{inspect(@metrics)}"

      rule.op not in [:gt, :lt] ->
        "unknown operator #{inspect(rule.op)}, expected :gt or :lt"

      rule.metric != :host_down and not is_number(rule.threshold) ->
        ":threshold must be a number, got #{inspect(rule.threshold)}"

      not (is_integer(rule.window_seconds) and rule.window_seconds > 0) ->
        ":window_seconds must be a positive integer, got #{inspect(rule.window_seconds)}"

      not is_number(rule.min_interval_seconds) ->
        ":min_interval_seconds must be a number, got #{inspect(rule.min_interval_seconds)}"

      not notifiers?(rule.notifiers) ->
        ":notifiers must be a keyword list"

      true ->
        nil
    end
  end

  defp notifiers?(nil), do: true
  defp notifiers?(%{} = notifiers), do: notifiers |> Map.to_list() |> notifiers?()
  defp notifiers?(notifiers), do: Keyword.keyword?(notifiers)

  # The value of :host_down is the time without events, and the limit is the window
  defp finish(%{metric: :host_down} = rule) do
    %{rule | op: :gt, threshold: rule.window_seconds}
  end

  defp finish(rule), do: rule
end
