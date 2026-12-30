defmodule Monitorex.DashboardDataTest do
  @moduledoc """
  The REST API and the exports of a mounted dashboard, over HTTP, with both
  storage backends.
  """
  use Monitorex.DashboardCase, async: false

  alias Monitorex.BrowserClient

  defp api(port, path) do
    response = BrowserClient.get(port, "/monitoring/api" <> path)
    assert {path, 200} == {path, response.status}
    assert %{"ok" => true, "data" => data} = Jason.decode!(response.body)
    {data, total(response)}
  end

  defp total(response) do
    case List.keyfind(response.headers, "x-total-count", 0) do
      {_name, count} -> String.to_integer(count)
      nil -> nil
    end
  end

  defp ids(events), do: Enum.map(events, & &1["path"])

  # What the export buttons of a page download, as JSON rows and as CSV
  defp exports(port, page) do
    html = BrowserClient.get(port, "/monitoring" <> page).body
    document = Floki.parse_document!(html)
    links = document |> Floki.find("a.export-btn") |> Floki.attribute("href")
    [csv, json] = for link <- links, do: BrowserClient.get(port, link)
    assert {page, 200, 200} == {page, csv.status, json.status}
    {Jason.decode!(json.body), csv.body}
  end

  for backend <- [:ets, :sqlite] do
    describe "the REST API with the #{backend} backend" do
      @describetag [{backend, true}]

      test "applies every filter before the limit", %{port: port} do
        start = System.system_time(:microsecond) - 1_000_000

        for i <- 1..60 do
          attrs = [
            path: "/#{i}",
            method: if(i <= 5, do: "POST", else: "GET"),
            status: if(rem(i, 2) == 0, do: 500, else: 200),
            timestamp: start + i * 1_000
          ]

          outbound(attrs)
          inbound(attrs)
        end

        since =
          (start + 21_000) |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()

        for direction <- ~w(outbound inbound) do
          get = fn query -> api(port, "/events?direction=#{direction}&" <> query) end

          assert {events, 5} = get.("method=POST")
          assert ids(events) == ~w(/5 /4 /3 /2 /1)
          assert {^events, 5} = get.("method=post")

          assert {events, 30} = get.("status=200&limit=10")
          assert length(events) == 10
          assert Enum.all?(events, &(&1["status"] == 200))

          assert {events, 30} = get.("status=200&limit=10&offset=25")
          assert ids(events) == ~w(/9 /7 /5 /3 /1)

          assert {events, 40} = get.("since=#{since}&limit=10")
          assert hd(ids(events)) == "/60"

          assert {[_, _], 2} = get.("method=POST&status=500&since=2020-01-01T00:00:00Z")
          assert {[], 0} = get.("method=DELETE")
        end

        assert {[], 0} = api(port, "/events?method=POST&host=other")
        assert {[_, _, _], 3} = api(port, "/events?method=POST&host=api.example.com&status=200")
      end

      test "treats malformed parameters as absent", %{port: port} do
        for i <- 1..60, do: outbound(path: "/#{i}")
        huge = String.duplicate("9", 30)

        for query <- [
              "status[]=1",
              "since[]=1",
              "method[]=GET",
              "host[]=x",
              "direction[]=inbound",
              "limit[]=1",
              "limit=abc",
              "limit=#{"x" <> huge}",
              "offset=abc",
              "offset[a]=1",
              "status=abc",
              "since=yesterday"
            ] do
          assert {^query, {events, 60}} = {query, api(port, "/events?" <> query)}
          assert {query, 50} == {query, length(events)}
        end

        assert {[], 60} = api(port, "/events?offset=#{huge}")
        assert {[], 0} = api(port, "/events?status=#{huge}")
        # An unknown class matches nothing, also when it is not a string
        assert {[], 0} = api(port, "/events?status_class[]=x")
        assert {[], 0} = api(port, "/events?direction=inbound&consumer[]=x&route[]=y")

        for query <- ["window[]=1", "window=abc", "host[]=x"] do
          assert {%{"window_seconds" => 300, "total_requests" => 60}, _} =
                   api(port, "/metrics?" <> query)
        end

        for window <- [huge, "9223372036854775807", "-#{huge}", "-5", "0"] do
          assert {%{"total_requests" => 60}, _} = api(port, "/metrics?window=#{window}")
        end

        assert BrowserClient.get(port, "/monitoring/api/events/#{huge}").status == 404
      end

      test "computes the metrics of one host from that host", %{port: port} do
        for _ <- 1..4, do: outbound(host: "a")
        for _ <- 1..6, do: outbound(host: "b", status: 500)

        assert {%{
                  "total_requests" => 4,
                  "total_errors" => 0,
                  "error_rate" => +0.0,
                  "window_requests" => 4,
                  "window_errors" => 0,
                  "window_error_rate" => +0.0
                }, _} = api(port, "/metrics?host=a")

        assert {%{
                  "total_requests" => 10,
                  "total_errors" => 6,
                  "error_rate" => 0.6,
                  "window_requests" => 10,
                  "window_errors" => 6,
                  "window_error_rate" => 60.0
                }, _} = api(port, "/metrics")

        assert {%{"error_rate" => nil, "window_requests" => 0}, _} =
                 api(port, "/metrics?host=unknown")
      end

      test "counts failed requests without a status in the window", %{port: port} do
        outbound(status: nil, status_class: :server_error)
        outbound(status: 404)
        outbound()
        assert {%{"window_errors" => 2, "window_requests" => 3}, _} = api(port, "/metrics")
      end

      test "says when a host was last seen", %{port: port} do
        before = System.system_time(:microsecond)
        outbound(host: "a")
        assert {%{"last_seen" => last_seen}, _} = api(port, "/hosts/a")
        assert last_seen >= before
        assert {[%{"last_seen" => ^last_seen}], _} = api(port, "/hosts")
      end
    end

    describe "the export buttons with the #{backend} backend" do
      @describetag [{backend, true}]

      test "of the detail pages export that host or route", %{port: port} do
        outbound(host: "a&b", path: "/one", status: 500)
        outbound(host: "a&b", path: "/one")
        outbound(host: "other", path: "/two")
        inbound(path: "/x?y&z", consumer: "alice")
        inbound(path: "/other", consumer: "bob")

        assert {[%{"path" => "/one", "requests" => 2, "error_rate" => 0.5}], csv} =
                 exports(port, "/host/a%26b")

        assert csv =~ "path,requests,errors,error_rate"
        assert csv =~ "/one,2,1,0.5,10.0,"
        refute csv =~ "/two"

        assert {[%{"consumer" => "alice", "avg_latency" => 10.0}], csv} =
                 exports(port, "/route/GET%3A%2Fx%3Fy%26z")

        assert csv =~ "alice"
        refute csv =~ "bob"
      end

      test "export with the filters of the page", %{port: port} do
        outbound(host: "a&b", path: "/1", status: 500)
        outbound(host: "a&b", path: "/2")
        outbound(host: "other", path: "/3", status: 500)
        inbound(consumer: "x&y", path: "/4")
        inbound(consumer: "z", path: "/4")
        inbound(consumer: "x&y", path: "/5", method: "POST")

        paths = fn page -> port |> exports(page) |> elem(0) |> ids() end

        assert paths.("/outbound_recent") == ~w(/3 /2 /1)
        assert paths.("/outbound_recent?host=a%26b") == ~w(/2 /1)
        assert paths.("/outbound_recent?host=a%26b&status_class=5xx") == ~w(/1)
        assert paths.("/inbound_recent?consumer=x%26y") == ~w(/5 /4)
        assert paths.("/inbound_recent?route=GET%3A%2F4&consumer=z") == ~w(/4)
        assert paths.("/timeline") == ~w(/3 /2 /1)
        assert paths.("/timeline?direction=inbound") == ~w(/5 /4 /4)
        assert paths.("/timeline?search=A%26B&status=server_error") == ~w(/1)
        assert paths.("/timeline?direction=inbound&method=POST") == ~w(/5)

        assert {[%{"host" => "a&b", "requests" => 2}], _csv} = exports(port, "?node=a%26b")
      end

      test "export the inbound timeline when there is no outbound traffic", %{port: port} do
        inbound()

        assert {[%{"direction" => "inbound"}], _csv} =
                 exports(port, "/timeline?direction=inbound")
      end

      test "fill the average latency of consumers", %{port: port} do
        inbound(consumer: "alice", duration_ms: 1.0)
        inbound(consumer: "alice", duration_ms: 2.0)
        assert {[%{"avg_latency" => 1.5}], csv} = exports(port, "/inbound_consumers")
        assert csv =~ "alice,2,0,3.0,1.5,"
      end

      test "links without parameters still answer", %{port: port} do
        outbound()
        inbound(consumer: "alice")

        for {page, status} <- [
              {"outbound_recent", 200},
              {"timeline", 200},
              {"route_detail", 200},
              {"host_detail", 404},
              {"host_detail/csv?host[]=x", 404},
              {"route_detail/csv?route=nocolon", 404},
              {"timeline/csv?direction=sideways", 404}
            ] do
          path = if page =~ "/", do: page, else: page <> "/csv"

          assert {page, status} ==
                   {page, BrowserClient.get(port, "/monitoring/export/" <> path).status}
        end
      end
    end
  end

  test "the metrics count more than 500 requests", %{port: port} do
    for _ <- 1..700, do: outbound()
    assert {%{"window_requests" => 700}, _} = api(port, "/metrics")
  end

  test "the request rate counts only the time that the buffer covers", %{port: port} do
    configure(:max_recent, 100)
    now = System.system_time(:microsecond)
    # 10 requests per second, of which the buffer holds the last 10 seconds
    for i <- 100..1//-1, do: outbound(timestamp: now - i * 100_000)

    assert {data, _} = api(port, "/metrics?window=300")
    assert data["window_seconds"] == 300
    assert_in_delta data["window_covered_seconds"], 10, 2
    assert_in_delta data["rps"], 10, 2

    assert {%{"window_covered_seconds" => 5}, _} = api(port, "/metrics?window=5")
  end

  test "the request rate is the one of the backend that is in use", %{port: port} do
    # Without the exqlite dependency, SQLite is not available and ETS takes its place
    configure(:storage_backend, Monitorex.Storage.NotInstalled)
    configure(:max_recent, 10)
    for _ <- 1..10, do: outbound()

    assert {%{"window_covered_seconds" => 1, "rps" => 10.0}, _} = api(port, "/metrics")
  end

  test "exports show the library that made the request", %{port: port} do
    outbound(source: :finch)
    assert {[%{"client" => "finch"}], _csv} = exports(port, "/")
  end
end
