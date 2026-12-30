defmodule Monitorex.HttpClientsTest do
  @moduledoc """
  Runs the real Finch and Hackney clients against a local server. The other
  tests hand-build telemetry metadata or mock Hackney, so they keep passing
  when a client release changes its telemetry or its return values.
  """
  use ExUnit.Case, async: false

  import Monitorex.LiveComponentFixtures, only: [reset_ets_tables: 0]

  alias Monitorex.Collector
  alias Monitorex.Collector.Handlers
  alias Monitorex.Notifiers.Discord
  alias Monitorex.Notifiers.Slack
  alias Monitorex.Storage
  alias Monitorex.TestHttpServer

  @alert %{
    alert_name: "High error rate",
    host: "api.example.com",
    metric: :error_rate,
    value: 0.25,
    threshold: 0.05,
    operator: :gt,
    reason: "error rate too high",
    timestamp: 1_700_000_000
  }

  describe "Finch telemetry" do
    setup do
      reset_ets_tables()
      if is_nil(Process.whereis(Collector)), do: start_supervised!(Collector)

      # The running Collector attaches these at boot, unless an earlier test
      # started it without the :finch source.
      handlers = [
        {:finch_start, [:finch, :request, :start], &Handlers.finch_start/4},
        {:finch, [:finch, :request, :stop], &Handlers.finch/4},
        {:finch_exception, [:finch, :request, :exception], &Handlers.finch/4},
        {:finch_recv, [:finch, :recv, :stop], &Handlers.finch_recv/4},
        {:finch_recv_exception, [:finch, :recv, :exception], &Handlers.finch_recv/4},
        {:finch_phase, [:finch, :queue, :start], &Handlers.finch_phase/4}
      ]

      attached =
        for {name, event, handler} <- handlers,
            :telemetry.attach({Collector, name}, event, handler, nil) == :ok,
            do: {Collector, name}

      on_exit(fn -> Enum.each(attached, &:telemetry.detach/1) end)

      start_supervised!({Finch, name: __MODULE__.Finch})
      :ok
    end

    test "records a completed request once" do
      url = TestHttpServer.start(200)
      request = Finch.build(:get, url <> "/users?token=secret")
      assert {:ok, %Finch.Response{status: 200}} = Finch.request(request, __MODULE__.Finch)

      assert [event] = recent_outbound()
      assert %{method: "GET", host: "127.0.0.1", path: "/users", status: 200} = event
      assert event.source == :finch
      assert event.duration_ms > 0
      assert [%{host: "127.0.0.1", requests: 1, errors: 0}] = Storage.list_hosts()
    end

    test "counts a 500 response as an error" do
      request = Finch.build(:post, TestHttpServer.start(500) <> "/orders", [], "{}")
      assert {:ok, %Finch.Response{status: 500}} = Finch.request(request, __MODULE__.Finch)

      assert [%{method: "POST", status: 500}] = recent_outbound()
      assert [%{requests: 1, errors: 1}] = Storage.list_hosts()
    end

    test "counts a refused connection as an error" do
      request = Finch.build(:get, "http://127.0.0.1:1/down")
      assert {:error, _} = Finch.request(request, __MODULE__.Finch)

      assert [%{path: "/down", status: nil, status_class: :server_error}] = recent_outbound()
      assert [%{requests: 1, errors: 1}] = Storage.list_hosts()
    end

    test "records streamed requests" do
      request = Finch.build(:get, TestHttpServer.start(200, "chunk") <> "/stream")
      collect = fn message, acc -> [message | acc] end

      assert {:ok, messages} = Finch.stream(request, __MODULE__.Finch, [], collect)
      assert {:data, "chunk"} in messages
      # The status is not part of the telemetry when the caller owns the accumulator
      assert [%{path: "/stream", error: nil}] = recent_outbound()
    end
  end

  describe "webhook notifiers over Hackney" do
    @describetag capture_log: true

    for notifier <- [Slack, Discord] do
      test "#{inspect(notifier)} posts JSON and returns :ok" do
        url = TestHttpServer.start(200)
        assert unquote(notifier).notify(@alert, url <> "/hook") == :ok

        assert_received {:http_request, "POST /hook HTTP/1.1\r\n" <> _ = raw}
        [headers, body] = String.split(raw, "\r\n\r\n", parts: 2)
        assert String.downcase(headers) =~ "content-type: application/json"
        assert body |> Jason.decode!() |> inspect() =~ "High error rate"
      end

      test "#{inspect(notifier)} returns the status when the webhook rejects the alert" do
        url = TestHttpServer.start(404, "no_team")
        assert unquote(notifier).notify(@alert, url) == {:error, {:http_error, 404}}
      end

      test "#{inspect(notifier)} returns an error when the webhook is unreachable" do
        assert {:error, _reason} = unquote(notifier).notify(@alert, "http://127.0.0.1:1/hook")
      end
    end
  end

  # Handlers cast to the Collector from the calling process, so a synchronous
  # call afterwards guarantees that every event was stored.
  defp recent_outbound do
    _ = :sys.get_state(Collector)
    Storage.list_recent_outbound()
  end
end
