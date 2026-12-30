defmodule Monitorex.Storage.Failures do
  @moduledoc false
  # A storage that fails does so for each event. This logs a kind of failure at most
  # once a minute per process, with the number of failures that were not logged.

  require Logger

  @interval_ms 60_000

  @spec warn(kind :: atom(), message :: String.t()) :: :ok
  def warn(kind, message) do
    key = {__MODULE__, kind}
    now = System.monotonic_time(:millisecond)

    case Process.get(key) do
      {logged_at, silent} when now - logged_at < @interval_ms ->
        Process.put(key, {logged_at, silent + 1})

      previous ->
        Process.put(key, {now, 0})
        Logger.warning("Monitorex: " <> message <> silent_text(previous))
    end

    :ok
  end

  defp silent_text({_logged_at, silent}) when silent > 0,
    do: " (and #{silent} more times since the last warning)"

  defp silent_text(_previous), do: ""
end
