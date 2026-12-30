defmodule Monitorex.Storage.BackendsTest do
  @moduledoc """
  Runs the same tests against each storage backend, because the documentation
  says that they are interchangeable.
  """
  use ExUnit.Case, async: false

  import Monitorex.StorageBackends

  alias Monitorex.Event
  alias Monitorex.Storage
  alias Monitorex.Storage.ETS
  alias Monitorex.Storage.SQLite

  @backends [ETS, SQLite]

  # One of each kind that the event handler produces
  defp sample_events do
    now = System.system_time(:microsecond)

    outbound = [
      %{host: "a_b", path: "/u", status: 200, status_class: :success, duration_ms: 10.0},
      %{host: "axb", path: "/x", status: 404, status_class: :client_error, duration_ms: 20.0},
      %{host: "::1", path: "/six", status: 301, status_class: :redirect, duration_ms: 30.0},
      %{host: "fe80", path: "/v", status: 200, status_class: :success, duration_ms: 1.0},
      %{host: "fe80::1", path: "/w", status: 200, status_class: :success, duration_ms: 1.0},
      %{host: "H1", path: "/up", status: 200, status_class: :success, duration_ms: 40.0},
      %{host: "h1", path: "/low", status: 200, status_class: :success, duration_ms: 50.0},
      %{host: "h1", path: "/low", status: 500, status_class: :server_error, duration_ms: 60.5},
      %{host: "h1", path: "/a%b", status: 200, status_class: :success, duration_ms: 60.5},
      %{host: "h1", path: nil, status: 200, status_class: :success, duration_ms: 1.0},
      %{host: nil, path: nil, method: nil, status_class: :server_error, duration_ms: 5.0},
      %{
        host: "down",
        path: "/r",
        status_class: :server_error,
        error: "refused",
        duration_ms: 1.0
      },
      %{
        host: "full",
        path: "/all",
        method: "PROPFIND",
        full_url: "https://full/all?q=1",
        status: 200,
        status_class: :success,
        duration_ms: 3000.0,
        request_headers: [{"accept", "a, b"}, {"x-é", "\"ü\""}],
        response_headers: [],
        request_body: "{\"a\":1}",
        response_body: <<31, 139, 8, 0, 255>>,
        slow: true
      }
    ]

    inbound = [
      %{path: "/it's:odd", status: 200, status_class: :success, duration_ms: 7.0},
      %{path: "/o", status: 200, status_class: :success, duration_ms: 7.0, consumer: "a:b"},
      %{path: "/o", status: 503, status_class: :server_error, duration_ms: 9.0, consumer: "a:b"},
      %{path: "/o", status: 201, status_class: :success, duration_ms: 9.0, consumer: "o'c"},
      %{path: "/s", status: 200, status_class: :success, duration_ms: 1.0, slow: true}
    ]

    events =
      Enum.map(outbound, &Map.merge(%{source: :finch, direction: :outbound, slow: false}, &1)) ++
        Enum.map(inbound, &Map.merge(%{source: :phoenix, direction: :inbound, slow: false}, &1))

    for {attrs, index} <- Enum.with_index(events) do
      struct(Event, Map.merge(%{method: "GET", timestamp: now + index}, attrs))
    end
  end

  defp outbound(attrs) do
    struct(
      %Event{
        source: :finch,
        direction: :outbound,
        method: "GET",
        host: "h1",
        path: "/a",
        status: 200,
        status_class: :success,
        duration_ms: 1.0,
        slow: false
      },
      attrs
    )
  end

  defp inbound(attrs) do
    outbound(Keyword.merge([source: :phoenix, direction: :inbound, host: nil], attrs))
  end

  defp backend, do: Application.fetch_env!(:monitorex, :storage_backend)

  defp everything do
    routes = Storage.list_routes()

    %{
      hosts: without_last_seen(Storage.list_hosts()),
      endpoints:
        Map.new(Storage.list_hosts(), fn %{host: host} ->
          {host, without_last_seen(Storage.list_endpoints_for_host(host))}
        end),
      routes: without_last_seen(routes),
      consumers: without_last_seen(Storage.list_consumers()),
      route_consumers:
        Map.new(routes, fn route ->
          key = "#{route.method}:#{route.path}"
          {key, Storage.list_consumers_for_route(key)}
        end),
      outbound: Storage.list_recent_outbound(),
      outbound_page: Storage.list_recent_outbound(limit: 3, offset: 2),
      outbound_h1: Storage.list_recent_outbound(host: "h1", status_class: :server_error),
      inbound: Storage.list_recent_inbound(),
      inbound_filtered: Storage.list_recent_inbound(route: "GET:/o", consumer: "a:b"),
      slow: {Storage.list_slow_outbound(), Storage.list_slow_inbound()},
      counts:
        {Storage.count_recent_outbound(), Storage.count_recent_inbound(),
         Storage.count_recent_outbound(host: "h1"),
         Storage.count_recent_inbound(route: "GET:/o", status_class: :server_error)}
    }
  end

  # The time of the call, which cannot be equal in two runs
  defp without_last_seen(entries) do
    assert Enum.all?(entries, &is_integer(&1.last_seen))
    Enum.map(entries, &Map.delete(&1, :last_seen))
  end

  test "return the same for the same events, before and after a cleanup" do
    events = sample_events()

    [ets, sqlite] =
      for backend <- @backends do
        use_backend(backend)
        Enum.each(events, &(:ok = backend.record_event(&1)))
        before_prune = everything()
        :ok = backend.prune()
        {before_prune, everything()}
      end

    {before_prune, after_prune} = ets
    assert before_prune == after_prune

    for {key, value} <- before_prune do
      assert {key, value} == {key, elem(sqlite, 0)[key]}
      assert {key, value} == {key, elem(sqlite, 1)[key]}
    end

    # Not only equal, but also what was recorded
    assert Enum.reverse(before_prune.outbound) ==
             Enum.filter(events, &(&1.direction == :outbound))

    assert Enum.reverse(before_prune.inbound) == Enum.filter(events, &(&1.direction == :inbound))
    assert [%{path: "/u"}] = before_prune.endpoints["a_b"]
    assert [%{path: "/six"}] = before_prune.endpoints["::1"]
    assert [%{path: "/v"}] = before_prune.endpoints["fe80"]
    assert Enum.all?(before_prune.hosts, &(&1.client == :finch))
  end

  test "apply the filters of the API in the same way" do
    now = System.system_time(:microsecond)

    results =
      for backend <- @backends do
        use_backend(backend)

        for i <- 1..60 do
          attrs = [
            path: "/#{i}",
            method: if(i <= 5, do: "POST", else: "GET"),
            status: if(rem(i, 2) == 0, do: 500, else: 200),
            timestamp: now + i * 1_000
          ]

          :ok = backend.record_event(outbound(attrs))
          :ok = backend.record_event(inbound(attrs))
        end

        for filters <- [
              [method: "POST"],
              [status: 500, method: "POST"],
              [since: now + 58_000],
              [since: now + 4_000, method: "POST", limit: 1],
              [method: "DELETE"]
            ] do
          paths = &Enum.map(&1, fn event -> event.path end)

          {paths.(Storage.list_recent_outbound(filters)),
           paths.(Storage.list_recent_inbound(filters)), Storage.count_recent_outbound(filters),
           Storage.count_recent_inbound(filters)}
        end
      end

    expected =
      for {paths, count} <- [
            {~w(/5 /4 /3 /2 /1), 5},
            {~w(/4 /2), 2},
            {~w(/60 /59 /58), 3},
            {~w(/5), 2},
            {[], 0}
          ],
          do: {paths, paths, count, count}

    assert results == [expected, expected]
  end

  for backend <- @backends do
    describe "#{inspect(backend)}" do
      setup do
        use_backend(unquote(backend))
      end

      test "keeps the percentiles after cleanups" do
        for ms <- 1..100 do
          backend().record_event(outbound(duration_ms: ms * 1.0))
          backend().record_event(inbound(duration_ms: ms * 1.0))
        end

        for _ <- 1..2 do
          assert [%{p50: 50.0, p95: 95.0, p99: 99.0}] = Storage.list_hosts()
          assert [%{p50: 50.0, p95: 95.0, p99: 99.0}] = Storage.list_routes()
          backend().prune()
        end
      end

      test "computes percentiles from the newest 200 requests" do
        for _ <- 1..300, do: backend().record_event(outbound(duration_ms: 1.0))
        backend().prune()
        for _ <- 1..190, do: backend().record_event(outbound(duration_ms: 500.0))

        for _ <- 1..2 do
          assert [%{requests: 490, p50: 500.0, p95: 500.0}] = Storage.list_hosts()
          backend().prune()
        end

        for _ <- 1..10, do: backend().record_event(outbound(duration_ms: 2.0))
        backend().prune()
        for _ <- 1..190, do: backend().record_event(outbound(duration_ms: 2.0))
        assert [%{p50: 2.0, p99: 2.0}] = Storage.list_hosts()
      end

      test "finds each listed event by its timestamp" do
        for attrs <- [[], [timestamp: 5], [timestamp: 5], [slow: true, timestamp: 5]] do
          backend().record_event(outbound(attrs))
          backend().record_event(inbound(attrs))
        end

        listed =
          Storage.list_recent_outbound() ++
            Storage.list_recent_inbound() ++
            Storage.list_slow_outbound() ++ Storage.list_slow_inbound()

        assert length(listed) == 10
        for event <- listed, do: assert(Storage.get_event(event.timestamp) == event)
        assert listed |> Enum.uniq() |> length() == 8
        assert Storage.get_event(4) == nil
      end

      test "keeps all events of the same microsecond" do
        for i <- 1..300 do
          backend().record_event(outbound(timestamp: 1_000, path: "/#{i}"))
        end

        events = Storage.list_recent_outbound(limit: 500)
        assert events |> Enum.uniq_by(& &1.path) |> length() == 300
        assert events |> Enum.uniq_by(& &1.timestamp) |> length() == 300
      end

      test "cuts bodies between characters" do
        Application.put_env(:monitorex, :max_body_bytes, 10)
        on_exit(fn -> Application.delete_env(:monitorex, :max_body_bytes) end)

        gzip = :binary.copy(<<31, 139>>, 20)

        backend().record_event(outbound(request_body: "123456789é1", response_body: gzip))

        assert [%{request_body: "123456789", response_body: cut}] =
                 Storage.list_recent_outbound()

        assert cut == binary_part(gzip, 0, 10)
      end

      test "a route key without a method matches nothing" do
        backend().record_event(inbound(consumer: "c"))
        assert Storage.list_consumers_for_route("no-separator") == []
        assert Storage.list_recent_inbound(route: "no-separator") == []
      end
    end
  end
end
