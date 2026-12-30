defmodule Monitorex.Alerts.WindowTest do
  use ExUnit.Case, async: false

  alias Monitorex.Alerts.Window
  alias Monitorex.Event

  @tables [:monitorex_alert_hosts, :monitorex_alert_counts, :monitorex_alert_durations]
  @now 1_800_000_000

  # The running application owns the tables, and nothing else records events
  setup do
    clear()
    on_exit(&clear/0)
  end

  defp clear do
    for table <- @tables, do: :ets.delete_all_objects(table)

    :ok
  end

  defp record(host, count, seconds_ago, attrs \\ []) do
    event = struct!(%Event{direction: :outbound, host: host, status: 200, duration_ms: 10}, attrs)
    for _ <- 1..count, do: Window.record(event, @now - seconds_ago)
  end

  defp value(metric, window, host \\ "h1") do
    metric |> Window.values(window, @now) |> Map.new() |> Map.get(host)
  end

  test "error_rate covers only the window" do
    record("h1", 100, 1800, status: 500)
    record("h1", 3, 200, status: 200)
    record("h1", 1, 10, status: 500)

    assert value(:error_rate, 60) == 1.0
    assert value(:error_rate, 300) == 0.25
    assert value(:error_rate, 3600) == 101 / 104
  end

  test "a request without a response is an error" do
    record("h1", 1, 0, status: nil, status_class: :server_error, duration_ms: nil)
    assert value(:error_rate, 60) == 1.0
    assert value(:p99_latency_ms, 60) == nil
  end

  test "latencies cover only the window, separately for each host" do
    record("h1", 50, 600, duration_ms: 9_000)
    record("h1", 98, 5, duration_ms: 100)
    record("h1", 2, 5, duration_ms: 2_500)
    record("h2", 10, 5, duration_ms: 1.5)
    record("h3", 9, 5, duration_ms: 1.5)

    assert_in_delta value(:avg_latency_ms, 300), 148, 0.001
    assert value(:p99_latency_ms, 300) == 2_500.0
    assert value(:p99_latency_ms, 300, "h2") == 1.5
    assert value(:p99_latency_ms, 300, "h3") == nil
  end

  test "rounds durations for p99 by at most 1%" do
    for ms <- [0.05, 0.333, 1.019, 19.99, 100, 123.4, 199, 201, 499, 501, 999, 1_000, 65_432] do
      clear()
      record("h1", 10, 0, duration_ms: ms)
      assert_in_delta value(:p99_latency_ms, 60), ms, ms * 0.0101
    end
  end

  test "requests_per_min is a rate, and 0 for a host that became silent" do
    for second <- 0..299, do: record("h1", 2, second)
    record("h2", 10, 400)

    assert_in_delta value(:requests_per_min, 300), 120, 0.5
    assert_in_delta value(:requests_per_min, 60), 120, 2.5
    assert value(:requests_per_min, 300, "h2") == 0
    assert value(:error_rate, 300, "h2") == nil
  end

  test "ignores inbound events and missing tables" do
    Window.record(%Event{direction: :inbound, host: "h1", status: 500}, @now)
    assert Window.hosts() == []

    on_exit(fn ->
      Application.stop(:monitorex)
      {:ok, _} = Application.ensure_all_started(:monitorex)
    end)

    Enum.each(@tables, &:ets.delete/1)

    assert Window.record(%Event{direction: :outbound, host: "h1", status: 200}, @now) == :ok
    assert Window.hosts() == []
    assert Enum.empty?(Window.values(:requests_per_min, 60, @now))
    assert Window.prune(300, @now) == :ok
  end

  test "prune/2 keeps the window and the hosts that can still be reported" do
    record("old", 1, 3_600 + 301)
    record("silent", 1, 3_600)
    record("h1", 1, 290)

    Window.prune(300, @now)

    assert Window.hosts() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["h1", "silent"]
    assert :ets.info(:monitorex_alert_counts, :size) == 1
    assert :ets.info(:monitorex_alert_durations, :size) == 1
    assert value(:error_rate, 300) == 0.0
  end

  test "prune/2 limits the number of hosts" do
    Application.put_env(:monitorex, :max_endpoints, 2)
    on_exit(fn -> Application.delete_env(:monitorex, :max_endpoints) end)
    for i <- 1..5, do: record("h#{i}", 1, i)

    Window.prune(300, @now)
    assert Window.hosts() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["h1", "h2"]
  end
end
