defmodule Monitorex.DashboardInteractionTest do
  @moduledoc """
  Uses the pages as a visitor does: clicks what is rendered, submits the forms
  that are rendered, and follows the navigation, under a mount prefix.
  """
  use Monitorex.DashboardCase, async: false

  alias Monitorex.BrowserApp
  alias Monitorex.BrowserClient
  alias Monitorex.DashboardLive

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), "/monitoring" <> path)
    view
  end

  # Opens the page that the last event navigated to, like the browser
  defp follow(view) do
    {to, _flash} = assert_redirect(view, 1_000)
    assert String.starts_with?(to, "/monitoring")
    {:ok, view, _html} = live(build_conn(), to)
    {view, to}
  end

  defp click(view, selector, text \\ nil) do
    view |> element(selector, text) |> render_click()
    follow(view)
  end

  defp query(url), do: url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
  defp title(view), do: view |> element("main h2, h2") |> render() |> text()
  defp rows(view), do: view |> render() |> Floki.parse_document!() |> Floki.find("tbody tr")

  defp cells(view, label) do
    for row <- rows(view),
        cell <- Floki.find(row, ~s(td[data-label="#{label}"])),
        do: cell |> Floki.text() |> String.trim()
  end

  # The address behind a cell of a table
  defp link(view, label, text) do
    [href] =
      for row <- rows(view),
          link <- Floki.find(row, ~s(td[data-label="#{label}"] a)),
          link |> Floki.text() |> String.trim() == text,
          href <- Floki.attribute(link, "href"),
          do: href

    href
  end

  defp card(view, label) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(".summary-card")
    |> Enum.find(&(&1 |> Floki.find(".summary-card-label") |> Floki.text() == label))
    |> Floki.find(".summary-card-value")
    |> Floki.text()
  end

  defp text(html), do: html |> Floki.parse_fragment!() |> Floki.text() |> String.trim()

  describe "auto refresh" do
    test "every page shows what was recorded after it was opened" do
      pages = %{
        "/" => "new.example.com",
        "/outbound_recent" => "https://new.example.com/new",
        "/host/new.example.com" => "https://new.example.com/new",
        "/inbound" => "/new-route",
        "/inbound_recent" => "/new-route",
        "/inbound_consumers" => "new-consumer",
        "/route/GET%3A%2Fnew-route" => "new-consumer",
        "/timeline" => "https://new.example.com/new"
      }

      views = for {path, expected} <- pages, do: {path, open(path), expected}

      for {path, view, expected} <- views do
        rows = view |> element("#page, [data-phx-component]") |> render()
        refute {path, rows =~ ~s(<td class="data-table-td">#{expected})} == {path, true}
      end

      outbound(host: "new.example.com", path: "/new", full_url: "https://new.example.com/new")
      inbound(path: "/new-route", consumer: "new-consumer")

      for {path, view, expected} <- views do
        send(view.pid, :refresh)
        # The first render handles the message, the second its update of the page
        render(view)
        content = view |> element("[data-phx-component]") |> render()
        assert {path, true} == {path, table_text(content) =~ expected}
      end
    end

    defp table_text(html) do
      html |> Floki.parse_fragment!() |> Floki.find("tbody, .timeline-list") |> Floki.text()
    end

    test "keeps the filter, the sorting, and the page number" do
      for i <- 1..60, do: outbound(host: "a.example.com", path: "/#{i}")
      outbound(host: "b.example.com")

      view = open("/outbound_recent?host=a.example.com&recent_page=2")
      assert length(rows(view)) == 10
      outbound(host: "a.example.com", path: "/61")
      send(view.pid, :refresh)
      render(view)
      assert length(rows(view)) == 11
    end

    test "reaches the browser by itself", %{port: port} do
      {:ok, view} = BrowserClient.join(port, "/monitoring")
      outbound(host: "later.example.com")
      assert BrowserClient.await_push(view, "diff", 5_000) =~ "later.example.com"
    end
  end

  describe "pagination" do
    test "of the recent feeds opens the next page of the same feed" do
      for i <- 1..60 do
        outbound(path: "/#{i}", full_url: "https://api.example.com/#{i}")
        inbound(path: "/#{i}")
      end

      for {path, column, oldest} <- [
            {"/outbound_recent", "URL", "https://api.example.com/1"},
            {"/inbound_recent", "Route", "GET:/1"}
          ] do
        first = open(path)
        assert length(rows(first)) == 50

        {view, _url} = click(first, "button.page-btn", "2")
        assert title(view) == title(open(path))
        assert length(rows(view)) == 10
        assert List.last(cells(view, column)) == oldest
        assert view |> element(".page-btn.active") |> render() |> text() == "2"
      end
    end

    test "of the recent feeds keeps the filters" do
      for i <- 1..60, do: outbound(host: "a&b", path: "/#{i}", status: 500)
      for i <- 1..5, do: outbound(path: "/other#{i}")

      first = open("/outbound_recent?host=a%26b&status_class=5xx")
      {view, _url} = click(first, "button.page-btn", "Next")
      assert length(rows(view)) == 10
      assert view |> element(~s(input[name="host"])) |> render() =~ ~s(value="a&amp;b")
    end

    test "works on the detail pages" do
      for i <- 1..30 do
        outbound(path: "/x", full_url: "https://api.example.com/#{i}")
        inbound(path: "/a/b", consumer: "c#{i}")
      end

      for path <- ["/host/api.example.com", "/route/GET%3A%2Fa%2Fb"] do
        {view, _url} = click(open(path), "button.page-btn", "2")
        assert title(view) == title(open(path))
        assert view |> element(".page-btn.active") |> render() |> text() == "2"
        assert view |> render() |> Floki.parse_document!() |> recent_rows() == 10
      end
    end

    defp recent_rows(document) do
      document |> Floki.find(".recent-table tbody tr") |> length()
    end

    test "offers no button for the gap in a long list" do
      for i <- 1..450, do: outbound(path: "/#{i}")
      view = open("/outbound_recent")
      assert render(view) =~ "1 / 9"

      for button <- view |> render() |> Floki.parse_document!() |> Floki.find(".page-btn"),
          [page] = Floki.attribute(button, "phx-value-page") do
        assert {_number, ""} = Integer.parse(page)
      end
    end

    test "ignores page numbers that do not exist" do
      for i <- 1..60, do: outbound(path: "/#{i}")

      for {number, active} <- [
            {"0", "1"},
            {"-3", "1"},
            {"x", "1"},
            {"999", "2"},
            {String.duplicate("9", 30), "1"}
          ] do
        view = open("/outbound_recent?recent_page=#{number}")

        assert {number, active} ==
                 {number, view |> element(".page-btn.active") |> render() |> text()}
      end
    end
  end

  describe "filters" do
    test "are inside a form, as the LiveView client requires" do
      outbound()
      inbound()

      for page <- Map.keys(DashboardLive.get_pages()) -- ["host", "route"] do
        html = render(open("/" <> page))
        document = Floki.parse_document!(html)

        for tag <- ~w(input select textarea) do
          controls = Floki.find(document, tag)

          assert {page, tag, length(controls)} ==
                   {page, tag, length(Floki.find(document, "form " <> tag))}

          assert Enum.all?(controls, &(Floki.attribute(&1, "name") != []))
          refute Enum.any?(controls, &(Floki.attribute(&1, "phx-change") != []))
        end

        # Without phx-submit, Enter would send the form to the server and reload
        for form <- Floki.find(document, "form") do
          assert [_] = Floki.attribute(form, "phx-change")
          assert [_] = Floki.attribute(form, "phx-submit")
          assert [_] = Floki.attribute(form, "phx-target")
          # The URL holds the filters. Sending them again after a reconnect would
          # lead away from the page number.
          assert ["ignore"] = Floki.attribute(form, "phx-auto-recover")
        end
      end
    end

    test "by host" do
      outbound(host: "a&b+c", path: "/1")
      outbound(host: "other", path: "/2")

      view = open("/outbound_recent")
      view |> form("#filter-host-form", host: "a&b+c") |> render_change()
      # The page stays, so the visitor can go on typing
      assert query(assert_patch(view))["host"] == "a&b+c"
      assert cells(view, "URL") == ["/1"]

      # Another host replaces the first one, and an empty field removes it
      view |> form("#filter-host-form", host: "other") |> render_submit()
      assert_patch(view)
      assert cells(view, "URL") == ["/2"]

      view |> form("#filter-host-form", host: "") |> render_change()
      refute Map.has_key?(query(assert_patch(view)), "host")
      assert length(rows(view)) == 2
    end

    test "by consumer, route, and status together" do
      inbound(consumer: "a&b", path: "/x+y", status: 500)
      inbound(consumer: "a&b", path: "/x+y")
      inbound(consumer: "a&b", path: "/other")
      inbound(consumer: "c", path: "/x+y")

      all = open("/inbound_recent")
      all |> form(~s(form[phx-change="filter_consumer"]), consumer: "a&b") |> render_change()
      {by_consumer, _url} = follow(all)
      assert length(rows(by_consumer)) == 3

      by_consumer
      |> form(~s(form[phx-change="filter_route"]), route: "GET:/x+y")
      |> render_change()

      {by_route, _url} = follow(by_consumer)
      assert length(rows(by_route)) == 2

      {by_status, _url} = click(by_route, ~s([phx-value-status_class="5xx"]))
      assert cells(by_status, "Consumer") == ["a&b"]

      by_status |> form(~s(form[phx-change="filter_consumer"]), consumer: "") |> render_change()
      {any_consumer, url} = follow(by_status)
      assert length(rows(any_consumer)) == 1
      refute Map.has_key?(query(url), "consumer")
    end

    test "of the overview stays when a column is sorted" do
      outbound(host: "a&b")
      outbound(host: "other")

      view = open("/")
      view |> form(~s(form[phx-change="select_node"]), select_node: "a&b") |> render_change()
      {filtered, _url} = follow(view)
      assert cells(filtered, "Host") == ["a&b"]
      {sorted, _url} = click(filtered, "th", "Avg")
      assert cells(sorted, "Host") == ["a&b"]
    end
  end

  describe "the timeline" do
    test "search box filters by what the visitor types" do
      outbound(host: "needle.example", path: "/n")
      outbound(host: "other.example", path: "/o")

      view = open("/timeline")
      view |> form("form.tl-search-wrap", search: "Needle") |> render_change()
      assert_patch(view)
      assert render(view) =~ "needle.example"
      refute view |> element("#timeline-list") |> render() =~ "other.example"

      view |> form("form.tl-search-wrap", search: "") |> render_change()
      assert_patch(view)
      assert view |> element("#timeline-list") |> render() =~ "other.example"
    end

    test "searches the whole recent buffer, not only the newest events" do
      outbound(host: "needle.example")
      inbound(path: "/needle")
      for i <- 1..150, do: {outbound(path: "/#{i}"), inbound(path: "/#{i}")}

      for direction <- ~w(outbound inbound) do
        html = render(open("/timeline?direction=#{direction}&search=needle"))
        assert html =~ "1 events"
        refute html =~ "No matching"
      end
    end

    test "says how many events match when it does not show them all" do
      for i <- 1..150, do: outbound(path: "/hit#{i}")

      view = open("/timeline?search=hit")

      assert view |> element(".page-subtitle") |> render() |> text() =~
               ~r/150 events\s+\(showing 50\)/

      {longer, _url} = click(view, ".tl-load-more")

      assert longer |> element(".page-subtitle") |> render() |> text() =~
               ~r/150 events\s+\(showing 100\)/

      # There is nothing more to load
      refute has_element?(longer, ".tl-load-more")
    end

    test "keeps the search when an event or another filter is selected" do
      outbound(path: "/x&y=z#1")
      outbound(path: "/x&y=z#1", status: 404)

      found = open("/timeline?" <> URI.encode_query(search: "x&y=z#1"))
      {client_errors, _url} = click(found, ~s([phx-value-status="client_error"]))
      {_view, url} = click(client_errors, ".timeline-item")

      assert %{"search" => "x&y=z#1", "status" => "client_error", "selected" => _} = query(url)
    end
  end

  describe "error rates" do
    test "are percentages in the host table and on the route page" do
      outbound(status: 500)
      outbound()
      inbound(path: "/r", status: 500)
      inbound(path: "/r")

      view = open("/")
      assert card(view, "Error Rate") == "50.0%"
      assert cells(view, "Error Rate") == ["50.0%"]
      assert card(open("/host/api.example.com"), "Error Rate") == "50.0%"
      assert card(open("/route/GET%3A%2Fr"), "Error Rate") == "50.0%"

      for status <- [200, 200, 200, 500], do: inbound(consumer: "one-in-four", status: status)
      assert "25.0%" in cells(open("/inbound_consumers"), "Error Rate")
    end
  end

  describe "links to the detail pages" do
    test "open the host" do
      for host <- ["api.example.com", "a&b?c#d/e%2F+f", "ünï.example"] do
        outbound(host: host, path: "/only")

        href = link(open("/"), "Host", host)

        assert String.starts_with?(href, "/monitoring/host/")
        {:ok, view, html} = live(build_conn(), href)
        assert title(view) == host
        assert card(view, "Total Requests") == "1"
        # The prefix of the page is not affected by the encoded characters
        assert html =~ ~s(href="/monitoring/timeline")
      end
    end

    test "open the route" do
      for path <- ["/a/b", "/x?y+z&w#1", "/%2F/ü"] do
        inbound(path: path)

        href = link(open("/inbound"), "Route", path)

        {:ok, view, _html} = live(build_conn(), href)
        assert title(view) == "GET:" <> path
        assert card(view, "Total Requests") == "1"
      end
    end

    test "work over a real connection", %{port: port} do
      inbound(path: "/a/b&c")
      page = BrowserClient.get(port, "/monitoring/inbound")
      [_, href] = Regex.run(~r{href="(/monitoring/route/[^"]+)"}, page.body)
      assert {:ok, view} = BrowserClient.join(port, href)
      assert view.html =~ "GET:/a/b&amp;c</h2>"
    end
  end

  describe "sorting" do
    test "keeps a host or route with reserved characters" do
      outbound(host: "a&b+c#d")
      inbound(path: "/x?y+z&w")

      {host, _url} = click(open("/host/" <> encode("a&b+c#d")), "th", "Path")
      assert title(host) == "a&b+c#d"
      assert card(host, "Total Requests") == "1"

      {route, _url} = click(open("/route/" <> encode("GET:/x?y+z&w")), "th.sortable", "Consumer")
      assert title(route) == "GET:/x?y+z&w"
      assert card(route, "Total Requests") == "1"
    end

    test "orders consumers by average latency" do
      inbound(consumer: "slow", duration_ms: 900.0)
      for _ <- 1..5, do: inbound(consumer: "fast", duration_ms: 1.0)
      for _ <- 1..9, do: inbound(consumer: "mid", duration_ms: 50.0)

      {descending, _url} = click(open("/inbound_consumers"), "th", "Avg Latency")
      assert cells(descending, "Consumer") == ["slow", "mid", "fast"]
      {ascending, _url} = click(descending, "th", "Avg Latency")
      assert cells(ascending, "Consumer") == ["fast", "mid", "slow"]
    end

    test "marks the sorted column" do
      outbound()
      inbound()

      for {path, column} <- [
            {"/", "Avg"},
            {"/inbound", "Route"},
            {"/inbound_consumers", "Consumer"},
            {"/host/api.example.com", "Path"},
            {"/route/GET%3A%2Fitems", "Consumer"}
          ] do
        {view, url} = click(open(path), "th.sortable", column)
        arrow = if query(url)["sort_dir"] == "asc", do: "▲", else: "▼"

        assert {path, ["#{column} #{arrow}"]} ==
                 {path,
                  view
                  |> render()
                  |> Floki.parse_document!()
                  |> Floki.find("th:has(.sort-indicator)")
                  |> Enum.map(&(&1 |> Floki.text() |> String.split() |> Enum.join(" ")))}
      end
    end
  end

  test "unknown and malformed parameters do not break a page", %{port: port} do
    outbound()

    unknown =
      "zq#{System.unique_integer([:positive])}_#{Base.encode16(:crypto.strong_rand_bytes(6))}"

    for path <- [
          "?#{unknown}=1",
          "/timeline?selected=abc",
          "/timeline?selected=#{String.duplicate("9", 30)}",
          "/timeline?selected[]=1&search[]=x&status[a]=b&method[]=GET&direction[]=inbound",
          "/outbound_recent?recent_page[]=1&host[]=a&status_class[]=2xx",
          "/outbound_recent?host=&recent_page=",
          "?page[]=timeline",
          "?page=host&host[]=a",
          "?sort_by[]=host&sort_dir=sideways",
          "/host",
          "/route",
          "?page=host&host="
        ] do
      assert {^path, %{status: 200}} = {path, BrowserClient.get(port, "/monitoring" <> path)}
      assert {^path, {:ok, _view}} = {path, BrowserClient.join(port, "/monitoring" <> path)}
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
  end

  test "every link of the menu opens its own page" do
    html = build_conn() |> get("/monitoring") |> html_response(200)

    links =
      html |> Floki.parse_document!() |> Floki.find("nav .nav-links a") |> Floki.attribute("href")

    assert links != []

    for "/monitoring/" <> page <- links, page != "" do
      assert {page, true} == {page, Map.has_key?(DashboardLive.get_pages(), page)}
    end
  end

  test "the client column shows the library that made the request" do
    outbound(source: :finch)
    assert cells(open("/"), "Client") == ["finch"]
  end

  describe "an open page of a user whose access changes" do
    setup do
      configure(:resolver, BrowserApp.SwitchResolver)
      configure(:browser_app_access, :all)
    end

    test "is left when the access is withdrawn", %{port: port} do
      view = open("/")
      timeline = open("/timeline")
      {:ok, browser} = BrowserClient.join(port, "/monitoring")

      configure(:browser_app_access, {:forbidden, "/login"})
      outbound(host: "new.example.com")

      # The timer of the page sends this message
      send(view.pid, :refresh)
      assert_redirect(view, "/login")
      timeline |> element("#timeline-search-form") |> render_change(%{"search" => "new"})
      assert_redirect(timeline, "/login")

      redirect = BrowserClient.await_push(browser, "redirect", 5_000)
      assert redirect =~ "/login"
    end

    test "loses and gets the actions of the alerts page" do
      Monitorex.AlertHistory.record_alert(%{
        id: 1,
        alert_name: "R",
        host: "a.example.com",
        metric: :error_rate,
        value: 1.0,
        threshold: 0.5,
        reason: "r",
        timestamp: 1_700_000_000,
        status: :firing
      })

      view = open("/alerts")
      assert has_element?(view, ".btn-ack")

      for {access, actions?} <- [{:read_only, false}, {:all, true}] do
        configure(:browser_app_access, access)
        send(view.pid, :refresh)
        render(view)
        assert {access, actions?} == {access, has_element?(view, ".btn-ack")}
      end
    end
  end

  test "access is checked on each navigation" do
    outbound()
    configure(:resolver, BrowserApp.SwitchResolver)
    configure(:browser_app_access, :all)
    view = open("/")
    configure(:browser_app_access, {:forbidden, "/login"})
    view |> element("th", "Avg") |> render_click()
    {to, _flash} = assert_redirect(view, 1_000)
    assert {:error, {:redirect, %{to: "/login"}}} = live(build_conn(), to)
  end

  defp encode(segment), do: URI.encode(segment, &URI.char_unreserved?/1)
end
