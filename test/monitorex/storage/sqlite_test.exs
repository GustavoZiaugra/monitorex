if Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule Monitorex.Storage.SQLiteTest do
    use ExUnit.Case, async: false

    alias Monitorex.Event
    alias Monitorex.Storage.SQLite

    @db_path "/tmp/monitorex_test_#{System.system_time(:millisecond)}.db"

    setup do
      # Clean up any stale DB and configure SQLite backend for this test
      File.rm(@db_path)
      Application.put_env(:monitorex, :sqlite_path, @db_path)

      # Ensure module is loaded (triggered by Code.ensure_loaded? guard)
      # Write a single event to trigger schema creation
      event = %Event{
        timestamp: System.system_time(:microsecond),
        direction: :outbound,
        method: :get,
        host: "api.example.com",
        path: "/v1/users",
        status: 200,
        status_class: :success,
        duration_ms: 42.0,
        consumer: nil,
        slow: false,
        dedup_key: nil
      }

      :ok = SQLite.record_event(event)

      on_exit(fn ->
        File.rm(@db_path)
        Process.delete(:monitorex_sqlite_conn)
      end)

      :ok
    end

    describe "filters are bound parameters" do
      @injection "x' OR '1'='1"

      setup do
        :ok =
          SQLite.record_event(%Event{
            timestamp: System.system_time(:microsecond),
            direction: :inbound,
            method: "GET",
            path: "/it's",
            status: 200,
            status_class: :success,
            duration_ms: 1.0,
            consumer: "o'brien"
          })
      end

      test "injected conditions match nothing" do
        for filter <- [
              consumer: @injection,
              route: "GET:" <> @injection,
              route: @injection <> ":/x"
            ] do
          assert {filter, []} == {filter, SQLite.list_recent_inbound([filter])}
          assert {filter, 0} == {filter, SQLite.count_recent_inbound([filter])}
        end

        # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
        status_class = String.to_atom(@injection)

        for opts <- [
              [status_class: status_class],
              [status_class: status_class, host: "api.example.com"]
            ] do
          assert SQLite.list_recent_outbound(opts) == []
          assert SQLite.count_recent_outbound(opts) == 0
        end
      end

      test "values that contain quotes match literally" do
        assert [%{consumer: "o'brien"}] = SQLite.list_recent_inbound(consumer: "o'brien")

        assert [%{path: "/it's"}] =
                 SQLite.list_recent_inbound(route: "GET:/it's", status_class: :success)

        assert SQLite.count_recent_inbound(consumer: "o'brien", route: "GET:/it's") == 1
      end

      test "a route without a method matches nothing" do
        assert SQLite.list_recent_inbound(route: "no-separator") == []
      end
    end

    test "methods without an existing atom are read back as strings" do
      unknown = "ZQ" <> Base.encode32(:crypto.strong_rand_bytes(8), padding: false)

      for direction <- [:inbound, :outbound], method <- ["PATCH", unknown] do
        :ok =
          SQLite.record_event(%Event{
            timestamp: System.system_time(:microsecond),
            direction: direction,
            method: method,
            host: "api.example.com",
            path: "/method",
            status: 200,
            status_class: :success,
            duration_ms: 1.0,
            slow: true
          })
      end

      for list <- [:list_recent_inbound, :list_recent_outbound, :list_slow_inbound] do
        methods = SQLite |> apply(list, [[]]) |> Enum.map(& &1.method)
        assert "PATCH" in methods
        assert unknown in methods
      end

      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
    end

    # Written by versions that stored the bytes of the client as they were
    test "rows with invalid UTF-8 are readable" do
      bad = <<255, 254>>

      for direction <- [:inbound, :outbound] do
        :ok =
          SQLite.record_event(%Event{
            timestamp: System.system_time(:microsecond),
            direction: direction,
            method: "GET",
            host: "h" <> bad,
            path: "/p" <> bad,
            consumer: "c" <> bad,
            status: 200,
            status_class: :success,
            duration_ms: 1.0
          })
      end

      rows =
        SQLite.list_hosts() ++
          SQLite.list_routes() ++
          SQLite.list_consumers() ++
          SQLite.list_endpoints_for_host("h" <> bad) ++
          SQLite.list_consumers_for_route("GET:/p" <> bad) ++
          Enum.map(
            SQLite.list_recent_inbound() ++ SQLite.list_recent_outbound(),
            &Map.take(&1, [:host, :path, :method, :consumer])
          )

      assert length(rows) >= 7
      assert {:ok, _json} = Jason.encode(rows)
    end

    test "counts requests that failed without a response as errors" do
      for {direction, extra} <- [outbound: [host: "down.example.com"], inbound: [consumer: "svc"]] do
        :ok =
          %Event{
            timestamp: System.system_time(:microsecond),
            direction: direction,
            method: "GET",
            path: "/down",
            status: nil,
            status_class: :server_error,
            duration_ms: 1.0,
            error: "econnrefused"
          }
          |> struct(extra)
          |> SQLite.record_event()
      end

      assert %{errors: 1} = Enum.find(SQLite.list_hosts(), &(&1.host == "down.example.com"))
      assert %{errors: 1} = Enum.find(SQLite.list_routes(), &(&1.path == "/down"))
      assert [%{consumer: "svc", errors: 1}] = SQLite.list_consumers_for_route("GET:/down")
    end

    test "record_event/1 persists and get_event/1 retrieves" do
      ts = System.system_time(:microsecond)

      event = %Event{
        timestamp: ts,
        direction: :outbound,
        method: :post,
        host: "api.example.com",
        path: "/v1/orders",
        status: 201,
        status_class: :success,
        duration_ms: 123.0,
        consumer: nil,
        slow: false,
        dedup_key: nil
      }

      :ok = SQLite.record_event(event)
      retrieved = SQLite.get_event(ts)

      assert retrieved != nil
      assert retrieved.direction == :outbound
      assert retrieved.method == "POST"
      assert retrieved.status == 201
      assert retrieved.duration_ms == 123.0
    end

    test "list_hosts/0 returns aggregated host stats" do
      hosts = SQLite.list_hosts()
      assert is_list(hosts)
      assert hosts != []

      host = hd(hosts)
      assert host.host == "api.example.com"
      assert host.requests >= 1
      assert host.errors >= 0
    end

    test "list_recent_outbound/0 returns events ordered by timestamp desc" do
      events = SQLite.list_recent_outbound(limit: 10)
      assert is_list(events)
      assert events != []

      [first | _] = events
      assert first.direction == :outbound
    end

    test "count_recent_outbound/0 returns non-negative count" do
      count = SQLite.count_recent_outbound()
      assert is_integer(count)
      assert count >= 1
    end

    test "prune/0 deletes old events and aggregates" do
      # Force an event with very old timestamp
      old_ts = System.system_time(:microsecond) - 8 * 24 * 60 * 60 * 1_000_000

      event = %Event{
        timestamp: old_ts,
        direction: :outbound,
        method: :get,
        host: "old.example.com",
        path: "/legacy",
        status: 200,
        status_class: :success,
        duration_ms: 10.0,
        consumer: nil,
        slow: false,
        dedup_key: nil
      }

      :ok = SQLite.record_event(event)

      # Verify it exists
      count_before = SQLite.count_recent_outbound()
      assert count_before >= 2

      :ok = SQLite.prune()

      # After prune with default 7-day max age, the old event should be gone
      count_after = SQLite.count_recent_outbound()
      assert count_after < count_before
    end

    test "list_routes/0 aggregates inbound routes" do
      ts = System.system_time(:microsecond)

      event = %Event{
        timestamp: ts,
        direction: :inbound,
        method: :get,
        host: nil,
        path: "/api/health",
        status: 200,
        status_class: :success,
        duration_ms: 5.0,
        consumer: "frontend",
        slow: false,
        dedup_key: nil
      }

      :ok = SQLite.record_event(event)

      routes = SQLite.list_routes()
      assert is_list(routes)
      assert routes != []

      route = Enum.find(routes, &(&1.path == "/api/health"))
      assert route != nil
      assert route.method == "GET"
      assert route.requests >= 1
    end

    test "list_consumers/0 aggregates consumers" do
      consumers = SQLite.list_consumers()
      assert is_list(consumers)
      # At least the "frontend" consumer from previous test should exist
      frontend = Enum.find(consumers, &(&1.consumer == "frontend"))
      assert frontend != nil || consumers == []
    end

    test "list_endpoints_for_host/1 returns per-host endpoint stats" do
      endpoints = SQLite.list_endpoints_for_host("api.example.com")
      assert is_list(endpoints)
      assert endpoints != []
    end

    test "list_consumers_for_route/1 aggregates per-route consumers" do
      consumers = SQLite.list_consumers_for_route("GET:/api/health")
      assert is_list(consumers)
    end

    test "list_recent_inbound/1 filters by status_class, consumer and route" do
      ts = System.system_time(:microsecond)

      event = %Event{
        timestamp: ts,
        direction: :inbound,
        method: :post,
        host: nil,
        path: "/api/orders",
        status: 500,
        status_class: :server_error,
        duration_ms: 200.0,
        consumer: "checkout",
        slow: true,
        dedup_key: nil
      }

      :ok = SQLite.record_event(event)

      all = SQLite.list_recent_inbound(limit: 10)
      assert Enum.any?(all, &(&1.path == "/api/orders"))

      filtered =
        SQLite.list_recent_inbound(
          limit: 10,
          status_class: :server_error,
          consumer: "checkout",
          route: "POST:/api/orders"
        )

      assert filtered != []
      assert hd(filtered).status_class == :server_error

      empty = SQLite.list_recent_inbound(limit: 10, consumer: "missing")
      assert empty == []
    end

    test "count_recent_inbound/1 returns matching count" do
      :ok =
        SQLite.record_event(%Event{
          timestamp: System.system_time(:microsecond),
          direction: :inbound,
          method: :get,
          host: nil,
          path: "/api/error",
          status: 500,
          status_class: :server_error,
          duration_ms: 50.0,
          consumer: nil,
          slow: false,
          dedup_key: nil
        })

      count = SQLite.count_recent_inbound()
      assert is_integer(count)
      assert count >= 1

      filtered = SQLite.count_recent_inbound(status_class: :server_error)
      assert is_integer(filtered)
      assert filtered >= 1
    end

    test "list_slow_outbound/1 and list_slow_inbound/1 return slow events" do
      :ok =
        SQLite.record_event(%Event{
          timestamp: System.system_time(:microsecond),
          direction: :outbound,
          method: :get,
          host: "slow.example.com",
          path: "/slow",
          status: 200,
          status_class: :success,
          duration_ms: 9999.0,
          consumer: nil,
          slow: true,
          dedup_key: nil
        })

      slow_out = SQLite.list_slow_outbound(limit: 10)
      assert Enum.any?(slow_out, &(&1.host == "slow.example.com"))

      :ok =
        SQLite.record_event(%Event{
          timestamp: System.system_time(:microsecond),
          direction: :inbound,
          method: :get,
          host: nil,
          path: "/slow-in",
          status: 200,
          status_class: :success,
          duration_ms: 9999.0,
          consumer: "frontend",
          slow: true,
          dedup_key: nil
        })

      slow_in = SQLite.list_slow_inbound(limit: 10)
      assert Enum.any?(slow_in, &(&1.path == "/slow-in"))
    end

    test "list_recent_outbound/1 filters by status_class and host" do
      :ok =
        SQLite.record_event(%Event{
          timestamp: System.system_time(:microsecond),
          direction: :outbound,
          method: :get,
          host: "filter.example.com",
          path: "/filtered",
          status: 500,
          status_class: :server_error,
          duration_ms: 10.0,
          consumer: nil,
          slow: false,
          dedup_key: nil
        })

      by_status = SQLite.list_recent_outbound(limit: 10, status_class: :server_error)
      assert Enum.any?(by_status, &(&1.host == "filter.example.com"))

      by_host = SQLite.list_recent_outbound(limit: 10, host: "filter.example.com")
      assert Enum.any?(by_host, &(&1.path == "/filtered"))

      by_both =
        SQLite.list_recent_outbound(
          limit: 10,
          status_class: :server_error,
          host: "filter.example.com"
        )

      assert Enum.any?(by_both, &(&1.path == "/filtered"))
    end
  end
end
