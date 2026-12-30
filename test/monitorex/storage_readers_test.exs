defmodule Monitorex.StorageReadersTest do
  @moduledoc """
  Alerts, metrics and the health check must not depend on the storage backend.
  """
  use ExUnit.Case, async: false

  import Monitorex.StorageBackends

  alias Monitorex.AlertHistory
  alias Monitorex.Alerts
  alias Monitorex.Collector
  alias Monitorex.Event
  alias Monitorex.Health
  alias Monitorex.PrometheusExporter
  alias Monitorex.Storage.ETS
  alias Monitorex.Storage.SQLite

  defp outbound(attrs) do
    struct(
      %Event{
        source: :finch,
        direction: :outbound,
        method: "GET",
        status: 200,
        status_class: :success,
        duration_ms: 1.0,
        slow: false
      },
      attrs
    )
  end

  defp inbound(attrs), do: outbound([source: :phoenix, direction: :inbound] ++ attrs)

  for backend <- [ETS, SQLite] do
    test "alerts, metrics and health read the data of #{inspect(backend)}" do
      use_backend(unquote(backend))

      rule = %{
        name: "R",
        metric: :error_rate,
        op: :gt,
        threshold: 0.05,
        window_seconds: 300,
        notifiers: []
      }

      host = "alerts-#{System.unique_integer([:positive])}"
      Application.put_env(:monitorex, :alerts, [rule])
      on_exit(fn -> Application.delete_env(:monitorex, :alerts) end)

      for _ <- 1..20 do
        Collector.handle_event(
          outbound(host: host, path: "/e", status: 500, status_class: :server_error)
        )

        Collector.handle_event(inbound(path: "/r", consumer: "c1"))
      end

      :sys.get_state(Collector)

      # The running Collector may have evaluated the rule first
      Alerts.evaluate()
      assert Enum.any?(AlertHistory.list_history(limit: 500), &(&1.host == host))

      text = PrometheusExporter.format()

      for line <- [
            ~s(monitorex_requests_total{host="#{host}",direction="outbound"} 20),
            ~s(monitorex_requests_total{host="#{host}",path="/e",direction="outbound",resource="endpoint"} 20),
            ~s(monitorex_requests_total{method="GET",path="/r",direction="inbound",resource="route"} 20),
            ~s(monitorex_requests_total{consumer="c1",direction="inbound",resource="consumer"} 20),
            ~s(monitorex_errors_total{host="#{host}",direction="outbound"} 20),
            ~s(monitorex_latency_seconds{host="#{host}",quantile="p99"} 0.001),
            ~s(monitorex_events_recent{direction="outbound"} 20),
            ~s(monitorex_events_recent{direction="inbound"} 20)
          ] do
        assert line in String.split(text, "\n")
      end

      health = Health.check()
      assert health.storage_backend == inspect(unquote(backend))
      assert health.stored_events == %{outbound: 20, inbound: 20}
      assert {:ok, _json} = Jason.encode(health)
    end
  end

  test "a p99 rule waits for ten requests" do
    use_backend(ETS)
    host = "p99-#{System.unique_integer([:positive])}"
    rule = %{name: "Slow", metric: :p99_latency_ms, op: :gt, threshold: 100.0}
    Application.put_env(:monitorex, :alerts, [rule])
    on_exit(fn -> Application.delete_env(:monitorex, :alerts) end)

    alert? = fn ->
      Alerts.evaluate()
      Enum.any?(AlertHistory.list_history(limit: 500), &(&1.host == host))
    end

    record = fn ->
      Collector.handle_event(outbound(host: host, path: "/", duration_ms: 500.0))
      :sys.get_state(Collector)
    end

    for _ <- 1..9, do: record.()
    refute alert?.()
    record.()
    assert alert?.()
  end
end
