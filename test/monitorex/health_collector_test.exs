defmodule Monitorex.HealthCollectorTest do
  @moduledoc "The health check with the real process and tables of the Collector."
  use ExUnit.Case, async: false

  alias Monitorex.{Collector, Event, Health}

  @moduletag :capture_log

  setup do
    restart = fn ->
      Application.stop(:monitorex)
      {:ok, _} = Application.ensure_all_started(:monitorex)
    end

    restart.()

    on_exit(fn ->
      Application.delete_env(:monitorex, :cleanup_interval_ms)
      restart.()
    end)
  end

  test "stays healthy after more requests than the recent table holds" do
    for i <- 1..600 do
      Collector.handle_event(%Event{
        direction: :outbound,
        method: "GET",
        host: "h1",
        path: "/p",
        status: 200,
        status_class: :success,
        duration_ms: 1.0,
        timestamp: i
      })
    end

    send(Collector, :cleanup)
    :sys.get_state(Collector)

    assert %{status: :healthy, ets_table_sizes: %{monitorex_outbound_recent: size}} =
             Health.check()

    assert size in 450..600
  end

  test "reports the uptime of the collector" do
    assert Health.check().uptime_seconds in 0..1
    Process.sleep(2_100)
    assert Health.check().uptime_seconds in 2..4
  end

  test "answers at once and reports the queue while the collector is busy" do
    # Unlike `:sys.suspend/1`, this also delays the answers to system messages, as a
    # callback that takes long does
    :erlang.suspend_process(Process.whereis(Collector))
    fill_queue = fn count -> for _ <- 1..count, do: send(Collector, :cleanup) end

    fill_queue.(1_500)
    {time, result} = :timer.tc(&Health.check/0)
    assert time < 1_000_000
    assert %{status: :degraded, message_queue_len: 1_500} = result

    fill_queue.(9_000)
    assert Health.check().status == :unhealthy
  end
end
