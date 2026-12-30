defmodule Monitorex.DashboardCase do
  @moduledoc """
  Test case for the dashboard inside a host application, mounted at `/monitoring`
  and served over HTTP. See `Monitorex.BrowserApp`.

  Each test gets empty storage. The tag `sqlite: true` selects the SQLite backend.
  Requests that a test makes to the dashboard are not recorded.
  """
  use ExUnit.CaseTemplate

  import ExUnit.CaptureLog

  alias Monitorex.AlertHistory
  alias Monitorex.Alerts
  alias Monitorex.BrowserApp
  alias Monitorex.Collector
  alias Monitorex.Event
  alias Monitorex.Storage.SQLite

  using do
    quote do
      import Monitorex.DashboardCase
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest

      @endpoint Monitorex.BrowserApp.Endpoint
      @moduletag :capture_log
    end
  end

  setup context do
    configure(:sources, [:phoenix])
    configure(:inbound_path_prefixes, ["/not-the-dashboard"])
    configure(:cleanup_interval_ms, 60_000)
    configure(:browser_app_router, BrowserApp.DocumentedRouter)

    if context[:sqlite] do
      path = Path.join(System.tmp_dir!(), "monitorex_#{System.unique_integer([:positive])}.db")
      configure(:storage_backend, SQLite)
      configure(:sqlite_path, path)
      Process.delete(:monitorex_sqlite_conn)
      on_exit(fn -> File.rm(path) end)
    end

    restart()
    on_exit(&restart/0)

    start_supervised!({BrowserApp.Endpoint, BrowserApp.endpoint_options()})
    {:ok, {_address, port}} = BrowserApp.Endpoint.server_info(:http)
    %{port: port}
  end

  @doc "Sets a `:monitorex` option until the end of the test."
  def configure(key, value) do
    previous = Application.fetch_env(:monitorex, key)
    Application.put_env(:monitorex, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:monitorex, key, value)
        :error -> Application.delete_env(:monitorex, key)
      end
    end)
  end

  @doc "Records an outbound event through the Collector and returns it."
  def outbound(attrs \\ []) do
    record(
      [source: :finch, direction: :outbound, host: "api.example.com", path: "/users"],
      attrs
    )
  end

  @doc "Records an inbound event through the Collector and returns it."
  def inbound(attrs \\ []) do
    record(
      [source: :phoenix, direction: :inbound, path: "/items", consumer: "svc-a"],
      attrs
    )
  end

  defp record(defaults, attrs) do
    status = Keyword.get(attrs, :status, 200)

    common = [
      method: "GET",
      status: status,
      status_class: Event.classify_status(status),
      duration_ms: 10.0,
      timestamp: System.system_time(:microsecond)
    ]

    event = struct!(Event, common |> Keyword.merge(defaults) |> Keyword.merge(attrs))
    Collector.handle_event(event)
    :sys.get_state(Collector)
    event
  end

  defp restart do
    capture_log(fn ->
      Application.stop(:monitorex)

      for name <- [Collector, Alerts, AlertHistory], pid = Process.whereis(name) do
        GenServer.stop(pid)
      end

      {:ok, _} = Application.ensure_all_started(:monitorex)
    end)
  end
end
