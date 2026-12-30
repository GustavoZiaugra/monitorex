if Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule Monitorex.Storage.SQLite do
    @moduledoc """
    SQLite-backed implementation of `Monitorex.Storage.Backend`.

    Stores telemetry events in a local SQLite database.  Designed for
    deployments that need durability across node restarts or lower
    in-memory footprint than the ETS backend.

    ## Configuration

        config :monitorex, :storage_backend, Monitorex.Storage.SQLite
        config :monitorex, :sqlite_path, "/var/lib/monitorex/data.db"

        # How long to keep events, and hosts or routes without requests (default: 7 days)
        config :monitorex, :sqlite_max_age_seconds, 7 * 24 * 60 * 60

    The default path is `:code.priv_dir(:monitorex) <> "/monitorex.db"`.
    A missing directory is created.

    ## The database file

    The database uses a write-ahead log, so SQLite creates two more files next to
    it, with the suffixes `-wal` and `-shm`. The path must be on a local disk.

    Space of expired events is used again, but the file does not become smaller.
    Run `VACUUM` with the `sqlite3` command to shrink it.

    A database of an older version of Monitorex is upgraded when it is opened, and
    keeps its data. Older versions cannot read the events of an upgraded database.

    ## Failures

    Monitoring must not stop the application. When the database cannot be opened, or
    is locked for longer than two seconds, events are dropped and lists are empty, and
    a warning is logged.
    """

    @behaviour Monitorex.Storage.Backend

    alias Exqlite.Sqlite3
    alias Monitorex.Event
    alias Monitorex.Storage.Failures
    alias Monitorex.Storage.Summary

    @default_limit 50

    @common_filters [:status_class, :status, :method, :since]
    @outbound_filters [:host | @common_filters]
    @inbound_filters [:consumer, :route | @common_filters]

    # Each process has its own connection, because a transaction belongs to one
    @connection :monitorex_sqlite_conn
    @locked :monitorex_sqlite_locked

    @retry_after_ms 5_000
    @busy_timeout_ms 2_000
    @locked_timeout_ms 20

    # Bytes of a duration in `aggregates.samples`
    @sample_bytes 8

    # Increase it with each change of the tables, and extend `create_schema/1`
    @schema_version 1

    @event_columns [
      timestamp: "INTEGER NOT NULL",
      direction: "TEXT NOT NULL",
      host: "TEXT",
      path: "TEXT",
      method: "TEXT",
      status: "INTEGER",
      status_class: "TEXT",
      duration_ms: "REAL",
      request_body: "TEXT",
      response_body: "TEXT",
      consumer: "TEXT",
      slow: "INTEGER",
      dedup_key: "TEXT"
    ]

    # Databases of 0.9.4 and older do not have these
    @new_event_columns [
      source: "TEXT",
      full_url: "TEXT",
      error: "TEXT",
      request_headers: "TEXT",
      response_headers: "TEXT"
    ]

    @new_aggregate_columns [host: "TEXT", path: "TEXT", client: "TEXT", samples: "BLOB"]

    @all_event_columns Keyword.keys(@event_columns ++ @new_event_columns)
    @select_events "SELECT #{Enum.join(@all_event_columns, ", ")} FROM events"

    @insert_event "INSERT INTO events (#{Enum.join(@all_event_columns, ", ")}) VALUES (" <>
                    Enum.map_join(1..length(@all_event_columns), ", ", &"?#{&1}") <> ");"

    @upsert_aggregate """
    INSERT INTO aggregates
      (key, type, requests, errors, total_duration, last_seen, host, path, samples, client)
    VALUES (?1, ?2, 1, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
    ON CONFLICT(key) DO UPDATE SET
      requests = requests + 1,
      errors = errors + ?3,
      total_duration = total_duration + ?4,
      last_seen = ?5,
      host = ?6,
      path = ?7,
      client = COALESCE(?9, client),
      samples = substr(CAST(COALESCE(samples, x'') || COALESCE(?8, x'') AS BLOB),
                       -#{Summary.max_samples() * @sample_bytes});
    """

    # ── Connection ──

    defp connection do
      path = Application.get_env(:monitorex, :sqlite_path) || default_db_path()

      case Process.get(@connection) do
        {:open, ^path, db} ->
          {:ok, db}

        {:failed, ^path, reason, failed_at} ->
          if now_ms() - failed_at < @retry_after_ms, do: {:error, reason}, else: connect(path)

        {:open, _other_path, db} ->
          Sqlite3.close(db)
          connect(path)

        _ ->
          connect(path)
      end
    end

    defp connect(path) do
      case open(path) do
        {:ok, db} ->
          Process.put(@connection, {:open, path, db})
          {:ok, db}

        {:error, reason} ->
          reason = "cannot open the SQLite database #{path}: #{describe(reason)}"
          Process.put(@connection, {:failed, path, reason, now_ms()})
          {:error, reason}
      end
    end

    defp open(path) do
      with :ok <- File.mkdir_p(Path.dirname(path)),
           {:ok, db} <- Sqlite3.open(path) do
        case prepare_database(db, path) do
          :ok ->
            {:ok, db}

          {:error, reason} ->
            Sqlite3.close(db)
            {:error, reason}
        end
      end
    end

    defp now_ms, do: System.monotonic_time(:millisecond)

    defp default_db_path do
      priv = :code.priv_dir(:monitorex)
      Path.join(to_string(priv), "monitorex.db")
    end

    # Without a write-ahead log each transaction waits for the disk, which limits
    # the Collector to about a hundred events per second.
    defp prepare_database(db, path) do
      set_busy_timeout(db, @busy_timeout_ms)

      with :ok <- sql_exec(db, "PRAGMA synchronous=NORMAL;"),
           {:ok, [[mode]]} <- sql_query(db, "PRAGMA journal_mode;", []),
           {:ok, version} <- schema_version(db) do
        if mode == "wal" and version >= @schema_version,
          do: :ok,
          else: one_at_a_time(path, fn -> set_up(db) end)
      end
    end

    # The pages of a dashboard open the database together after a restart, and SQLite
    # lets connections fail that change the journal mode at the same time.
    defp one_at_a_time(path, fun) do
      :global.trans({{__MODULE__, path}, self()}, fun, [node()])
    end

    defp set_up(db) do
      # This fails while another system process uses the database. The next connection
      # tries again.
      _ = sql_query(db, "PRAGMA journal_mode=WAL;", [])
      transaction(db, fn -> upgrade(db) end)
    end

    # PRAGMA busy_timeout would replace the busy handler of newer exqlite versions
    defp set_busy_timeout(db, timeout_ms) do
      if function_exported?(Sqlite3, :set_busy_timeout, 2) do
        Sqlite3.set_busy_timeout(db, timeout_ms)
      else
        Sqlite3.execute(db, "PRAGMA busy_timeout=#{timeout_ms};")
      end
    end

    defp schema_version(db) do
      with {:ok, [[version]]} <- sql_query(db, "PRAGMA user_version;", []), do: {:ok, version}
    end

    # Another process can have done it before this one got the lock
    defp upgrade(db) do
      with {:ok, version} <- schema_version(db) do
        if version < @schema_version, do: create_schema(db), else: :ok
      end
    end

    defp create_schema(db) do
      with :ok <-
             exec_all(db, [
               "CREATE TABLE IF NOT EXISTS events (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  #{Enum.map_join(@event_columns, ", ", fn {name, type} -> "#{name} #{type}" end)}
                );",
               "CREATE TABLE IF NOT EXISTS aggregates (
                  key TEXT PRIMARY KEY,
                  type TEXT NOT NULL,
                  requests INTEGER DEFAULT 0,
                  errors INTEGER DEFAULT 0,
                  total_duration REAL DEFAULT 0.0,
                  last_seen INTEGER DEFAULT 0
                );"
             ]),
           :ok <- add_columns(db, "events", @new_event_columns),
           :ok <- add_columns(db, "aggregates", @new_aggregate_columns) do
        exec_all(db, [
          "CREATE INDEX IF NOT EXISTS idx_events_timestamp ON events(timestamp);",
          # The lists of recent events sorted all events that these two found
          "DROP INDEX IF EXISTS idx_events_direction;",
          "DROP INDEX IF EXISTS idx_events_status_class;",
          "CREATE INDEX IF NOT EXISTS idx_events_recent ON events(direction, timestamp);",
          "CREATE INDEX IF NOT EXISTS idx_events_status ON events(direction, status_class, timestamp);",
          "CREATE INDEX IF NOT EXISTS idx_events_slow ON events(direction, timestamp) WHERE slow = 1;",
          "CREATE INDEX IF NOT EXISTS idx_events_host ON events(host);",
          "CREATE INDEX IF NOT EXISTS idx_aggregates_last_seen ON aggregates(last_seen);",
          "PRAGMA user_version=#{@schema_version};"
        ])
      end
    end

    defp add_columns(db, table, columns) do
      with {:ok, rows} <- sql_query(db, "PRAGMA table_info(#{table});", []) do
        existing = Enum.map(rows, fn [_index, name | _] -> name end)

        exec_all(
          db,
          for(
            {name, type} <- columns,
            to_string(name) not in existing,
            do: "ALTER TABLE #{table} ADD COLUMN #{name} #{type};"
          )
        )
      end
    end

    # ── Write callbacks ──

    @impl true
    def record_event(%Event{} = event) do
      event = Summary.prepare(event)

      case write(fn db -> insert_event(db, event) end) do
        :ok -> :ok
        {:error, reason} -> Failures.warn(:write, "dropped an event: #{describe(reason)}")
      end
    end

    @impl true
    def prune do
      max_age_seconds =
        Application.get_env(:monitorex, :sqlite_max_age_seconds, 7 * 24 * 60 * 60)

      cutoff = (System.system_time(:second) - max_age_seconds) * 1_000_000

      result =
        write(fn db ->
          with :ok <- sql_exec(db, "DELETE FROM events WHERE timestamp < ?1;", [cutoff]) do
            sql_exec(db, "DELETE FROM aggregates WHERE last_seen < ?1;", [cutoff])
          end
        end)

      case result do
        :ok -> :ok
        {:error, reason} -> Failures.warn(:prune, "removed no old events: #{describe(reason)}")
      end
    end

    # After the database was locked for the whole timeout, the next events do not
    # wait as long, or the queue of the Collector would grow until the lock is gone.
    defp write(fun) do
      with {:ok, db} <- connection() do
        case {transaction(db, fn -> fun.(db) end), Process.get(@locked, false)} do
          {:ok, true} ->
            Process.delete(@locked)
            set_busy_timeout(db, @busy_timeout_ms)
            :ok

          {{:error, :busy}, false} ->
            Process.put(@locked, true)
            set_busy_timeout(db, @locked_timeout_ms)
            {:error, :busy}

          {result, _locked?} ->
            result
        end
      end
    end

    defp insert_event(db, event) do
      with {:ok, timestamp} <- free_timestamp(db, event.timestamp),
           :ok <- sql_exec(db, @insert_event, event_to_row(%{event | timestamp: timestamp})) do
        update_aggregates(db, event)
      end
    end

    # `get_event/1` finds events by their timestamp. Two events can happen in the
    # same microsecond, so the second one moves to the next free timestamp.
    defp free_timestamp(db, timestamp) do
      sql = """
      SELECT CASE WHEN EXISTS (SELECT 1 FROM events WHERE timestamp = ?1) THEN
        (SELECT e.timestamp + 1 FROM events e
         WHERE e.timestamp >= ?1
           AND NOT EXISTS (SELECT 1 FROM events n WHERE n.timestamp = e.timestamp + 1)
         ORDER BY e.timestamp LIMIT 1)
      ELSE ?1 END;
      """

      with {:ok, [[free]]} <- sql_query(db, sql, [timestamp]), do: {:ok, free}
    end

    defp update_aggregates(db, %Event{direction: :outbound} = event) do
      host = event.host || "unknown"

      with :ok <- upsert_aggregate(db, "host", host, event, host: host, sample: true) do
        upsert_aggregate(db, "endpoint", "#{host}:#{event.path}", event,
          host: host,
          path: event.path
        )
      end
    end

    defp update_aggregates(db, %Event{direction: :inbound} = event) do
      with :ok <- upsert_aggregate(db, "route", route_key(event), event, sample: true) do
        if event.consumer,
          do: upsert_aggregate(db, "consumer", event.consumer, event, []),
          else: :ok
      end
    end

    defp upsert_aggregate(db, type, name, event, columns) do
      sql_exec(db, @upsert_aggregate, [
        "#{type}:#{name}",
        type,
        if(Event.error?(event), do: 1, else: 0),
        event.duration_ms || 0.0,
        System.system_time(:microsecond),
        columns[:host],
        columns[:path],
        if(columns[:sample] && event.duration_ms, do: {:blob, <<event.duration_ms::float-64>>}),
        atom_to_text(event.source)
      ])
    end

    defp route_key(event), do: "#{event.method}:#{event.path}"

    # ── Read callbacks ──

    @impl true
    def list_hosts do
      "host:"
      |> aggregates()
      |> Enum.map(fn {name, agg} -> Summary.host(name, agg, agg.samples) end)
      |> Summary.sort()
    end

    @impl true
    def list_endpoints do
      "endpoint:"
      |> aggregates()
      |> Enum.map(fn {name, agg} ->
        {host, path} = if agg.host, do: {agg.host, agg.path}, else: split_endpoint(name)

        path
        |> Event.valid_utf8()
        |> Summary.endpoint(agg)
        |> Map.put(:host, Event.valid_utf8(host))
      end)
      |> Summary.sort()
    end

    @impl true
    def list_endpoints_for_host(host) do
      "endpoint:#{host}:"
      |> aggregates()
      # The prefix of "fe80" is also the one of "fe80::1"
      |> Enum.filter(fn {_name, agg} -> agg.host in [nil, host] end)
      |> Enum.map(fn {name, agg} ->
        path = if agg.host, do: Event.valid_utf8(agg.path), else: name
        Summary.endpoint(path, agg)
      end)
      |> Summary.sort()
    end

    # Rows of 0.9.4 and older hold the host and the path only in the key. The host
    # can be an IPv6 address.
    defp split_endpoint(name) do
      case String.split(name, ":/", parts: 2) do
        [host, path] -> {host, "/" <> path}
        [_] -> name |> String.split(":", parts: 2) |> List.to_tuple()
      end
    end

    @impl true
    def list_recent_outbound(opts \\ []),
      do: list_recent("outbound", opts, @outbound_filters)

    @impl true
    def list_routes do
      "route:"
      |> aggregates()
      |> Enum.map(fn {name, agg} -> Summary.route(name, agg, agg.samples) end)
      |> Summary.sort()
    end

    @impl true
    def list_consumers do
      "consumer:"
      |> aggregates()
      |> Enum.map(fn {name, agg} -> Summary.consumer(name, agg) end)
      |> Summary.sort()
    end

    @impl true
    def list_recent_inbound(opts \\ []),
      do: list_recent("inbound", opts, @inbound_filters)

    @impl true
    def list_consumers_for_route(route_key) do
      {where, params} = build_where("inbound", route: route_key)

      "SELECT consumer,
              COUNT(*) as requests,
              SUM(CASE WHEN status >= 400 OR status_class IN ('client_error', 'server_error')
                  THEN 1 ELSE 0 END) as errors,
              SUM(duration_ms) as total_duration,
              MAX(timestamp) as last_seen
       FROM events
       WHERE #{where} AND consumer IS NOT NULL
       GROUP BY consumer;"
      |> read(params)
      |> Enum.map(fn [consumer, requests, errors, total_duration, last_seen] ->
        Summary.consumer(Event.valid_utf8(consumer), %{
          requests: requests,
          errors: errors,
          total_duration: total_duration,
          last_seen: last_seen
        })
      end)
      |> Summary.sort()
    end

    @impl true
    def get_event(timestamp) when is_integer(timestamp) do
      case read("#{@select_events} WHERE timestamp = ?1 LIMIT 1;", [timestamp]) do
        [row] -> row_to_event(row)
        [] -> nil
      end
    end

    @impl true
    def count_recent_outbound(opts \\ []),
      do: count_recent("outbound", opts, @outbound_filters)

    @impl true
    def count_recent_inbound(opts \\ []),
      do: count_recent("inbound", opts, @inbound_filters)

    @impl true
    def list_slow_outbound(opts \\ []), do: list_slow("outbound", opts)

    @impl true
    def list_slow_inbound(opts \\ []), do: list_slow("inbound", opts)

    # ── Private: queries ──

    # The keys that start with `prefix`, without it. LIKE would treat "_" and "%"
    # as wildcards, ignore the case, and read the whole table.
    defp aggregates(prefix) do
      # ";" is the character after ":"
      upper_bound = binary_part(prefix, 0, byte_size(prefix) - 1) <> ";"

      "SELECT key, requests, errors, total_duration, last_seen, host, path, client, samples
       FROM aggregates WHERE key >= ?1 AND key < ?2;"
      |> read([prefix, upper_bound])
      |> Enum.map(fn [
                       key,
                       requests,
                       errors,
                       total_duration,
                       last_seen,
                       host,
                       path,
                       client,
                       samples
                     ] ->
        name = binary_part(key, byte_size(prefix), byte_size(key) - byte_size(prefix))

        {Event.valid_utf8(name),
         %{
           requests: requests,
           errors: errors,
           total_duration: total_duration,
           last_seen: last_seen,
           host: host,
           path: path,
           client: safe_atom(client),
           samples: for(<<sample::float-64 <- samples || "">>, do: sample)
         }}
      end)
    end

    defp list_recent(direction, opts, filters) do
      limit = Keyword.get(opts, :limit, @default_limit)
      offset = Keyword.get(opts, :offset, 0)
      {where, params} = build_where(direction, Keyword.take(opts, filters))
      count = length(params)

      "#{@select_events} WHERE #{where} ORDER BY timestamp DESC, id DESC
       LIMIT ?#{count + 1} OFFSET ?#{count + 2};"
      |> read(params ++ [limit, offset])
      |> Enum.map(&row_to_event/1)
    end

    defp list_slow(direction, opts) do
      "#{@select_events} WHERE direction = ?1 AND slow = 1
       ORDER BY timestamp DESC, id DESC LIMIT ?2;"
      |> read([direction, Keyword.get(opts, :limit, @default_limit)])
      |> Enum.map(&row_to_event/1)
    end

    defp count_recent(direction, opts, filters) do
      {where, params} = build_where(direction, Keyword.take(opts, filters))

      case read("SELECT COUNT(*) FROM events WHERE #{where};", params) do
        [[count]] -> count
        [] -> 0
      end
    end

    # Every value is a bound parameter: these filters come from the query string
    # of the REST API, which has no authentication.
    defp build_where(direction, opts) do
      {clauses, params} =
        [
          {"direction =", direction},
          {"status_class =", opts[:status_class] && to_string(opts[:status_class])},
          {"status =", opts[:status]},
          # Older versions stored methods as they came
          {"UPPER(method) =", opts[:method] && Event.normalize_method(opts[:method])},
          {"timestamp >=", opts[:since]},
          {"host =", opts[:host]},
          {"consumer =", opts[:consumer]}
          | route_conditions(opts[:route])
        ]
        |> Enum.reject(fn {_condition, value} -> is_nil(value) end)
        |> Enum.with_index(1)
        |> Enum.map(fn {{condition, value}, index} -> {"#{condition} ?#{index}", value} end)
        |> Enum.unzip()

      {Enum.join(clauses, " AND "), params}
    end

    defp route_conditions(nil), do: []

    defp route_conditions(route) do
      case String.split(route, ":", parts: 2) do
        [method, path] -> [{"COALESCE(method, '') =", method}, {"COALESCE(path, '') =", path}]
        # Not a "METHOD:/path" key, so no route can match
        [other] -> [{"method =", other}, {"path =", ""}]
      end
    end

    # ── Private: SQL ──

    defp read(sql, params) do
      with {:ok, db} <- connection(), {:ok, rows} <- sql_query(db, sql, params) do
        rows
      else
        {:error, reason} ->
          Failures.warn(:read, "cannot read stored events: #{describe(reason)}")
          []
      end
    end

    # IMMEDIATE takes the write lock at the start, so that an event waits for it once
    defp transaction(db, fun) do
      with :ok <- sql_exec(db, "BEGIN IMMEDIATE;") do
        try do
          with :ok <- fun.(), do: sql_exec(db, "COMMIT;")
        rescue
          exception ->
            Sqlite3.execute(db, "ROLLBACK;")
            reraise exception, __STACKTRACE__
        else
          :ok ->
            :ok

          {:error, reason} ->
            Sqlite3.execute(db, "ROLLBACK;")
            {:error, reason}
        end
      end
    end

    defp exec_all(db, statements) do
      Enum.reduce_while(statements, :ok, fn sql, :ok ->
        case sql_exec(db, sql) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end

    defp sql_exec(db, sql, params \\ []) do
      with_statement(db, sql, params, fn statement ->
        case Sqlite3.step(db, statement) do
          :busy -> {:error, :busy}
          {:error, reason} -> {:error, reason}
          _done_or_row -> :ok
        end
      end)
    end

    defp sql_query(db, sql, params) do
      with_statement(db, sql, params, &Sqlite3.fetch_all(db, &1))
    end

    defp with_statement(db, sql, params, fun) do
      with {:ok, statement} <- Sqlite3.prepare(db, sql) do
        try do
          :ok = Sqlite3.bind(statement, params)
          fun.(statement)
        after
          Sqlite3.release(db, statement)
        end
      end
    end

    defp describe(:busy), do: "the database is locked"
    defp describe(reason) when is_binary(reason), do: reason
    defp describe(reason), do: inspect(reason)

    # ── Private: rows ──

    # In the order of @all_event_columns
    defp event_to_row(event) do
      [
        event.timestamp,
        to_string(event.direction),
        event.host,
        event.path,
        event.method,
        event.status,
        atom_to_text(event.status_class),
        event.duration_ms,
        event.request_body,
        event.response_body,
        event.consumer,
        slow_to_integer(event.slow),
        serialize_dedup_key(event.dedup_key),
        atom_to_text(event.source),
        event.full_url,
        event.error,
        encode_headers(event.request_headers),
        encode_headers(event.response_headers)
      ]
    end

    defp row_to_event([
           timestamp,
           direction,
           host,
           path,
           method,
           status,
           status_class,
           duration_ms,
           request_body,
           response_body,
           consumer,
           slow,
           dedup_key,
           source,
           full_url,
           error,
           request_headers,
           response_headers
         ]) do
      # The method stays a string: clients choose it, so it may not exist as an atom.
      # Older versions stored text that is not valid UTF-8.
      Event.sanitize(%Event{
        timestamp: timestamp,
        direction: safe_atom(direction),
        host: host,
        path: path,
        method: method,
        status: status,
        status_class: safe_atom(status_class),
        duration_ms: duration_ms,
        request_body: request_body,
        response_body: response_body,
        consumer: consumer,
        slow: slow && slow == 1,
        dedup_key: dedup_key,
        source: safe_atom(source),
        full_url: full_url,
        error: error,
        request_headers: decode_headers(request_headers),
        response_headers: decode_headers(response_headers)
      })
    end

    defp atom_to_text(nil), do: nil
    defp atom_to_text(atom), do: to_string(atom)

    # Older versions stored "" for an event without a status class
    defp safe_atom(text) when text in [nil, ""], do: nil

    defp safe_atom(text) do
      String.to_existing_atom(text)
    rescue
      ArgumentError -> nil
    end

    defp slow_to_integer(nil), do: nil
    defp slow_to_integer(slow), do: if(slow, do: 1, else: 0)

    defp encode_headers(nil), do: nil

    defp encode_headers(headers) do
      Jason.encode!(for {name, value} <- headers, do: [header_text(name), header_text(value)])
    end

    defp header_text(text) when is_binary(text), do: Event.valid_utf8(text)
    defp header_text(atom) when is_atom(atom), do: to_string(atom)
    defp header_text(other), do: inspect(other)

    defp decode_headers(nil), do: nil

    defp decode_headers(json) do
      case Jason.decode(json) do
        {:ok, headers} when is_list(headers) -> for [name, value] <- headers, do: {name, value}
        _ -> nil
      end
    end

    defp serialize_dedup_key(nil), do: nil
    defp serialize_dedup_key({pid, ref}) when is_pid(pid), do: "#{inspect(pid)}:#{inspect(ref)}"
    defp serialize_dedup_key(key) when is_binary(key), do: key
    defp serialize_dedup_key(_), do: nil
  end
end
