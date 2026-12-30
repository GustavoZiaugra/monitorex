defmodule Monitorex.Storage.SQLiteFileTest do
  @moduledoc """
  What can go wrong with the database file: missing, locked, of an older version.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Monitorex.StorageBackends

  alias Exqlite.Sqlite3
  alias Monitorex.Event
  alias Monitorex.Storage.SQLite

  # As created by 0.9.4
  @old_schema """
  CREATE TABLE events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp INTEGER NOT NULL, direction TEXT NOT NULL,
    host TEXT, path TEXT, method TEXT, status INTEGER, status_class TEXT, duration_ms REAL,
    request_body TEXT, response_body TEXT, consumer TEXT, slow INTEGER, dedup_key TEXT);
  CREATE INDEX idx_events_timestamp ON events(timestamp);
  CREATE INDEX idx_events_direction ON events(direction);
  CREATE INDEX idx_events_host ON events(host);
  CREATE INDEX idx_events_status_class ON events(status_class);
  CREATE TABLE aggregates (
    key TEXT PRIMARY KEY, type TEXT NOT NULL, requests INTEGER DEFAULT 0, errors INTEGER DEFAULT 0,
    total_duration REAL DEFAULT 0.0, last_seen INTEGER DEFAULT 0);
  """

  setup do
    path = Path.join(temporary_directory(), "monitorex.db")
    use_sqlite_path(path)
    %{path: path}
  end

  defp event(attrs \\ []) do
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

  defp open(path) do
    {:ok, db} = Sqlite3.open(path)
    on_exit(fn -> Sqlite3.close(db) end)
    db
  end

  defp query(db, sql) do
    {:ok, statement} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, statement)
    :ok = Sqlite3.release(db, statement)
    rows
  end

  defp lock(db), do: Sqlite3.execute(db, "BEGIN IMMEDIATE;")

  test "creates missing directories", %{path: path} do
    nested = Path.join([Path.dirname(path), "not", "there", "data.db"])
    use_sqlite_path(nested)
    assert SQLite.record_event(event()) == :ok
    assert [%{host: "h"}] = SQLite.list_hosts()
    assert File.exists?(nested)
  end

  test "drops events and warns once when the database cannot be opened", %{path: path} do
    File.write!(path, "a file, not a directory")
    use_sqlite_path(Path.join(path, "data.db"))

    log =
      capture_log(fn ->
        for _ <- 1..10, do: assert(SQLite.record_event(event()) == :ok)
        assert SQLite.prune() == :ok
        assert SQLite.list_hosts() == []
        assert SQLite.list_recent_outbound([]) == []
        assert SQLite.count_recent_inbound([]) == 0
        assert SQLite.get_event(1) == nil
      end)

    assert [_, _] = String.split(log, "dropped an event")
    assert log =~ path
  end

  test "drops events when the file is not a database", %{path: path} do
    File.write!(path, String.duplicate("not a database", 1000))
    log = capture_log(fn -> assert SQLite.record_event(event()) == :ok end)
    assert log =~ "not a database"
    assert File.read!(path) =~ "not a database"
  end

  test "uses a write-ahead log, which does not wait for the disk", %{path: path} do
    :ok = SQLite.record_event(event())
    assert query(open(path), "PRAGMA journal_mode;") == [["wal"]]
  end

  test "warns about an event that a lock prevents, and records the next ones", %{path: path} do
    :ok = SQLite.record_event(event())
    other = open(path)
    :ok = lock(other)

    log =
      capture_log(fn ->
        {microseconds, results} =
          :timer.tc(fn -> for _ <- 1..5, do: SQLite.record_event(event()) end)

        assert Enum.uniq(results) == [:ok]
        # It waits for the lock once, not for each statement and event
        assert microseconds < 5_000_000
      end)

    assert log =~ "dropped an event"
    # Reading does not need the lock
    assert SQLite.count_recent_outbound([]) == 1

    :ok = Sqlite3.execute(other, "COMMIT;")
    :ok = SQLite.record_event(event())
    assert SQLite.count_recent_outbound([]) == 2
    assert [%{requests: 2}] = SQLite.list_hosts()
  end

  test "stores an event with its aggregates or not at all", %{path: path} do
    :ok = SQLite.record_event(event())
    other = open(path)

    :ok =
      Sqlite3.execute(other, """
      CREATE TRIGGER fail BEFORE INSERT ON aggregates WHEN NEW.key LIKE 'endpoint:%'
      BEGIN SELECT RAISE(ABORT, 'no endpoints'); END;
      """)

    log = capture_log(fn -> assert SQLite.record_event(event(path: "/new")) == :ok end)

    assert log =~ "no endpoints"
    assert SQLite.count_recent_outbound([]) == 1
    assert [%{requests: 1}] = SQLite.list_hosts()

    :ok = Sqlite3.execute(other, "DROP TRIGGER fail;")
    :ok = SQLite.record_event(event(path: "/new"))
    assert [%{requests: 2}] = SQLite.list_hosts()
  end

  test "prune/0 writes nothing when nothing has expired", %{path: path} do
    for _ <- 1..50, do: SQLite.record_event(event())
    other = open(path)
    [[1]] = query(other, "SELECT 1 FROM events LIMIT 1;")
    version = query(other, "PRAGMA data_version;")

    :ok = SQLite.prune()
    assert query(other, "PRAGMA data_version;") == version

    # and removes what has
    eight_days_ago = System.system_time(:microsecond) - 8 * 24 * 60 * 60 * 1_000_000
    :ok = SQLite.record_event(event(timestamp: eight_days_ago))
    :ok = Sqlite3.execute(other, "UPDATE aggregates SET last_seen = 1 WHERE type = 'endpoint';")
    :ok = SQLite.prune()
    assert SQLite.count_recent_outbound([]) == 50
    assert SQLite.list_endpoints_for_host("h") == []
    assert [%{requests: 51}] = SQLite.list_hosts()
  end

  describe "a database of 0.9.4" do
    setup %{path: path} do
      db = open(path)
      now = System.system_time(:microsecond)

      :ok =
        Sqlite3.execute(db, """
        #{@old_schema}
        INSERT INTO events (timestamp, direction, host, path, method, status, status_class,
                            duration_ms, response_body, consumer, slow)
        VALUES (#{now}, 'outbound', 'a.example', '/one', 'GET', 200, 'success', 12.5, 'body', NULL, 0),
               (#{now}, 'outbound', '::1', '/six', 'GET', NULL, '', 1.0, NULL, NULL, 1),
               (#{now + 1}, 'inbound', NULL, '/in', 'POST', 500, 'server_error', 2.0, NULL, 'c', 0);
        INSERT INTO aggregates VALUES
          ('host:a.example', 'host', 40, 2, 500.0, #{now}),
          ('endpoint:a.example:/one', 'endpoint', 40, 2, 500.0, #{now}),
          ('host:::1', 'host', 1, 0, 1.0, #{now}),
          ('endpoint:::1:/six', 'endpoint', 1, 0, 1.0, #{now}),
          ('route:POST:/in', 'route', 7, 7, 14.0, #{now}),
          ('consumer:c', 'consumer', 7, 7, 14.0, #{now});
        """)

      :ok = Sqlite3.close(db)
      %{now: now}
    end

    test "keeps its data", %{now: now} do
      assert [%{host: "a.example", requests: 40, errors: 2, p99: nil}, %{host: "::1"}] =
               SQLite.list_hosts()

      assert [%{path: "/one", requests: 40}] = SQLite.list_endpoints_for_host("a.example")
      assert [%{path: "/six", requests: 1}] = SQLite.list_endpoints_for_host("::1")
      assert [%{method: "POST", path: "/in", requests: 7}] = SQLite.list_routes()
      assert [%{consumer: "c", requests: 7}] = SQLite.list_consumers()

      assert [one, six] = Enum.sort_by(SQLite.list_recent_outbound([]), & &1.path)
      assert %{path: "/one", response_body: "body", timestamp: ^now, source: nil} = one
      assert %{path: "/six", status: nil, status_class: nil, slow: true} = six
      assert %{consumer: "c", request_headers: nil} = SQLite.get_event(now + 1)
    end

    test "continues to count, with the fields and percentiles that were missing" do
      event =
        event(host: "a.example", path: "/one", error: "e", request_headers: [{"accept", "*/*"}])

      :ok = SQLite.record_event(event)
      assert [%{requests: 41, p50: 1.0}, _] = SQLite.list_hosts()
      assert [%{path: "/one", requests: 41}] = SQLite.list_endpoints_for_host("a.example")
      assert [%{source: :finch, error: "e"} = latest | _] = SQLite.list_recent_outbound([])
      assert latest.request_headers == [{"accept", "*/*"}]
    end

    test "is upgraded once when several processes open it", %{path: path} do
      results =
        1..20
        |> Task.async_stream(fn _ -> length(SQLite.list_hosts()) end, max_concurrency: 20)
        |> Enum.map(fn {:ok, count} -> count end)

      assert Enum.uniq(results) == [2]
      rows = query(open(path), "PRAGMA table_info(events);")
      columns = Enum.map(rows, &Enum.at(&1, 1))
      assert columns == Enum.uniq(columns)
      assert "request_headers" in columns
    end
  end
end
