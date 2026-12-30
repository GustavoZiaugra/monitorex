defmodule Monitorex.Collector.Handlers do
  @moduledoc false

  # These functions are defined in a separate module so telemetry does not emit
  # the "local function" warning. See :telemetry.attach/4 docs for details.
  #
  # Telemetry detaches a handler that raises, which would stop the monitoring of
  # all requests. So a request that cannot be recorded is skipped and logged.

  require Logger

  alias Monitorex.Collector
  alias Monitorex.EventHandler

  @log_interval_s 60

  def tesla(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_tesla_event/4, [event_name, measurements, metadata, config])
  end

  def tesla_start(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_tesla_start_event/4, [event_name, measurements, metadata, config])
  end

  def finch(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_finch_event/4, [event_name, measurements, metadata, config])
  end

  def finch_start(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_finch_start_event/4, [event_name, measurements, metadata, config])
  end

  def finch_recv(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_finch_recv_event/4, [event_name, measurements, metadata, config])
  end

  def finch_phase(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_finch_phase_event/4, [event_name, measurements, metadata, config])
  end

  def req(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_req_event/4, [event_name, measurements, metadata, config])
  end

  def phoenix(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_phoenix_event/4, [event_name, measurements, metadata, config])
  end

  def phoenix_start(event_name, measurements, metadata, config) do
    record(&EventHandler.handle_phoenix_start_event/4, [
      event_name,
      measurements,
      metadata,
      config
    ])
  end

  defp record(handler, args) do
    case apply(handler, args) do
      nothing when nothing in [nil, :ok] -> :ok
      event -> Collector.handle_event(event)
    end
  catch
    kind, reason ->
      log_failure(kind, reason, __STACKTRACE__)
      :ok
  end

  # At most once a minute. The message of the exception and the arguments of the
  # functions are left out, because they can hold headers and bodies.
  defp log_failure(kind, reason, stacktrace) do
    now = System.monotonic_time(:second)
    last = :persistent_term.get({__MODULE__, :last_failure}, nil)

    if is_nil(last) or now - last >= @log_interval_s do
      :persistent_term.put({__MODULE__, :last_failure}, now)

      Logger.warning(
        "Monitorex could not record a request: #{describe(kind, reason)} at #{location(stacktrace)}. " <>
          "Monitoring continues. This message appears at most once a minute."
      )
    end
  end

  defp describe(:error, reason), do: inspect(Exception.normalize(:error, reason).__struct__)
  defp describe(kind, _reason), do: to_string(kind)

  defp location(stacktrace) do
    stacktrace
    |> Enum.take(3)
    |> Enum.map_join(", ", fn {module, function, args, _location} ->
      arity = if is_list(args), do: length(args), else: args
      Exception.format_mfa(module, function, arity)
    end)
  end
end
