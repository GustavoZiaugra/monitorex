defmodule Monitorex.CollectorStorageTest do
  @moduledoc """
  The Collector must survive its storage, and must not grow without limit.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Monitorex.StorageBackends

  alias Monitorex.Collector
  alias Monitorex.Event
  alias Monitorex.Health
  alias Monitorex.LiveComponentFixtures
  alias Monitorex.Storage
  alias Monitorex.Storage.ETS
  alias Monitorex.Storage.SQLite

  @growing_tables [
    :monitorex_outbound_duration_samples,
    :monitorex_inbound_duration_samples,
    :monitorex_dedup
  ]

  defmodule BrokenBackend do
    @moduledoc false
    def record_event(_event), do: raise("disk on fire")
    def prune, do: exit(:disk_on_fire)
    def list_hosts, do: []
  end

  defmodule FailingBackend do
    @moduledoc false
    def record_event(_event), do: raise("disk on fire")
    def prune, do: :ok
    def list_hosts, do: []
    def count_recent_outbound(_opts), do: 0
    def count_recent_inbound(_opts), do: 0
  end

  defmodule SlowBackend do
    @moduledoc false
    def record_event(_event), do: receive(do: (:continue -> :ok))
    def prune, do: :ok
    def list_hosts, do: []
    def count_recent_outbound(_opts), do: 0
    def count_recent_inbound(_opts), do: 0
  end

  setup do
    # This module starts its own Collector, which creates the same tables
    Application.stop(:monitorex)

    on_exit(fn ->
      for key <- [:clients, :sources, :endpoint_ttl, :dedup_ttl, :storage_backend],
          do: Application.delete_env(:monitorex, key)

      Application.ensure_all_started(:monitorex)
    end)

    Application.put_env(:monitorex, :sources, [])
  end

  defp event(attrs) do
    struct(
      %Event{
        source: :finch,
        direction: :outbound,
        method: "GET",
        host: "h",
        path: "/a",
        status: 200,
        status_class: :success,
        duration_ms: 1.0,
        slow: false
      },
      attrs
    )
  end

  defp start_collector do
    start_supervised!(Collector, restart: :temporary)
  end

  defp cleanup(pid) do
    send(pid, :cleanup)
    :sys.get_state(pid)
  end

  test "uses ETS and warns when the backend is not available" do
    # As without exqlite, where Monitorex.Storage.SQLite is not compiled
    Application.put_env(:monitorex, :storage_backend, Monitorex.Storage.NotCompiled)

    log =
      capture_log(fn ->
        pid = start_collector()
        for _ <- 1..5, do: Collector.handle_event(event([]))
        cleanup(pid)
      end)

    assert [_, _] = String.split(log, "Monitorex.Storage.NotCompiled is not available")
    assert log =~ "exqlite"
    assert Storage.backend() == ETS
    assert [%{host: "h", requests: 5}] = Storage.list_hosts()
  end

  test "survives a backend that raises or exits" do
    Application.put_env(:monitorex, :storage_backend, BrokenBackend)

    log =
      capture_log(fn ->
        pid = start_collector()
        for _ <- 1..10, do: Collector.handle_event(event([]))
        cleanup(pid)
        cleanup(pid)
        assert Process.alive?(pid)
      end)

    assert [_, _] = String.split(log, "disk on fire")
    assert log =~ ":disk_on_fire"
  end

  test "survives a database that cannot be opened" do
    file = Path.join(temporary_directory(), "file")
    File.write!(file, "")
    use_sqlite_path(Path.join(file, "data.db"))
    Application.put_env(:monitorex, :storage_backend, SQLite)

    capture_log(fn ->
      pid = start_collector()
      for _ <- 1..10, do: Collector.handle_event(event([]))
      cleanup(pid)
      assert Process.alive?(pid)
      assert Storage.list_hosts() == []
    end)
  end

  test "the health check tells when events are not stored, and when they are again" do
    blocker = Path.join(temporary_directory(), "file")
    File.write!(blocker, "")
    use_sqlite_path(Path.join(blocker, "data.db"))
    Application.put_env(:monitorex, :storage_backend, SQLite)

    capture_log(fn ->
      pid = start_collector()
      assert %{status: :healthy, storage_ok: true} = Health.check()

      Collector.handle_event(event([]))
      :sys.get_state(pid)
      assert %{status: :degraded, storage_ok: false} = Health.check()

      # Also while a later failure is only counted and not logged
      cleanup(pid)
      Collector.handle_event(event([]))
      :sys.get_state(pid)
      assert %{status: :degraded, storage_ok: false} = Health.check()

      use_sqlite_path(Path.join(temporary_directory(), "data.db"))
      Collector.handle_event(event([]))
      :sys.get_state(pid)
      assert %{status: :healthy, storage_ok: true} = Health.check()
    end)
  end

  test "the health check tells when a backend raises" do
    Application.put_env(:monitorex, :storage_backend, FailingBackend)

    capture_log(fn ->
      pid = start_collector()
      Collector.handle_event(event([]))
      :sys.get_state(pid)
      assert %{status: :degraded, storage_ok: false} = Health.check()
    end)
  end

  test "the health check answers while the Collector is busy" do
    Application.put_env(:monitorex, :storage_backend, SlowBackend)
    pid = start_collector()
    for _ <- 1..5, do: Collector.handle_event(event([]))

    # For the uptime, which is in seconds
    Process.sleep(1_100)
    assert {microseconds, health} = :timer.tc(&Health.check/0)
    assert microseconds < 1_000_000
    assert %{collector_alive: true, message_queue_len: queued, uptime_seconds: uptime} = health
    assert queued in 4..5
    # 1.1 seconds can contain the start of two seconds
    assert uptime in 1..2
    for _ <- 1..5, do: send(pid, :continue)
  end

  test "cleanup removes everything that belongs to expired hosts and routes" do
    Application.put_env(:monitorex, :clients, [:tesla, :finch])
    Application.put_env(:monitorex, :endpoint_ttl, 0)
    Application.put_env(:monitorex, :dedup_ttl, 0)
    pid = start_collector()

    for i <- 1..500 do
      key = {self(), i}
      Collector.handle_event(event(direction: :inbound, path: "/users/#{i}", dedup_key: key))
      Collector.handle_event(event(host: "h#{i}", dedup_key: key))
    end

    :sys.get_state(pid)
    # Only outbound requests can be reported twice
    assert :ets.info(:monitorex_dedup, :size) == 500
    assert Storage.count_recent_inbound() == 500
    Process.sleep(5)
    cleanup(pid)

    assert Storage.list_hosts() == []
    assert Storage.list_routes() == []

    for table <- @growing_tables do
      assert {table, 0} == {table, :ets.info(table, :size)}
    end
  end

  test "cleanup keeps recent dedup keys, and a limited number of samples" do
    Application.put_env(:monitorex, :clients, [:tesla, :finch])
    pid = start_collector()
    for i <- 1..1000, do: Collector.handle_event(event(dedup_key: {self(), i}))
    cleanup(pid)

    assert :ets.info(:monitorex_dedup, :size) == 1000
    assert :ets.info(:monitorex_outbound_duration_samples, :size) == 200

    Collector.handle_event(event(dedup_key: {self(), 1}))
    :sys.get_state(pid)
    assert [%{requests: 1000}] = Storage.list_hosts()
  end

  test "trimmed hosts lose their samples" do
    LiveComponentFixtures.reset_ets_tables()
    Application.put_env(:monitorex, :max_endpoints, 10)
    on_exit(fn -> Application.delete_env(:monitorex, :max_endpoints) end)
    for i <- 1..50, do: ETS.record_event(event(host: "h#{i}"))
    ETS.prune()
    assert length(Storage.list_hosts()) == 10
    assert :ets.info(:monitorex_outbound_duration_samples, :size) == 10
  end
end
