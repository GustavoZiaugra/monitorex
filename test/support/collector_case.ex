defmodule Monitorex.CollectorCase do
  @moduledoc """
  For tests that send real HTTP traffic and look at what the Collector stored.

  Each test runs with a new Collector, started with the configuration of the
  `@tag monitorex: [...]` of the test, so the telemetry handlers and the
  deduplication are set up as in a host application.
  """
  use ExUnit.CaseTemplate

  import ExUnit.CaptureLog

  alias Monitorex.Collector
  alias Monitorex.LiveComponentFixtures
  alias Monitorex.Storage

  using do
    quote do
      import Monitorex.CollectorCase
    end
  end

  setup context do
    config = context[:monitorex] || []
    previous = for {key, _value} <- config, do: {key, Application.fetch_env(:monitorex, key)}

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:monitorex, key, value)
          :error -> Application.delete_env(:monitorex, key)
        end
      end

      restart_collector()
    end)

    Application.put_all_env(monitorex: config)
    restart_collector()
  end

  @doc "Restarts the Collector of the application, with empty tables."
  def restart_collector do
    :ok = Supervisor.terminate_child(Monitorex.Supervisor, Collector)

    # The Collector does not detach its handlers when its supervisor stops it
    for %{id: {Collector, _name} = id} <- :telemetry.list_handlers([]), do: :telemetry.detach(id)

    # An earlier test may still own tables with these names
    LiveComponentFixtures.delete_ets_tables()

    # The default sources log a warning about :req
    capture_log(fn ->
      {:ok, _pid} = Supervisor.restart_child(Monitorex.Supervisor, Collector)
    end)

    :ok
  end

  # Handlers cast to the Collector from the process of the request, so after a
  # synchronous call every event of the calling process was stored.
  def sync, do: :sys.get_state(Collector)

  def recent_outbound do
    sync()
    Storage.list_recent_outbound()
  end

  def recent_inbound do
    sync()
    Storage.list_recent_inbound()
  end

  @doc "The requests and errors of each outbound host."
  def host_counts do
    sync()
    Map.new(Storage.list_hosts(), &{&1.host, {&1.requests, &1.errors}})
  end

  @doc "The requests and errors of each inbound path."
  def route_counts do
    sync()
    Map.new(Storage.list_routes(), &{&1.path, {&1.requests, &1.errors}})
  end
end
