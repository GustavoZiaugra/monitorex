defmodule Monitorex.DashboardRoutesTest do
  @moduledoc """
  Requests every route that `http_dashboard/1` mounts through a real endpoint,
  router and root layout, and connects each LiveView page.
  """
  use ExUnit.Case, async: false

  import Monitorex.LiveComponentFixtures
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Monitorex.TestEndpoint

  @pages ~w(/ /outbound /outbound_recent /inbound /inbound_consumers /inbound_recent
            /timeline /alerts /host/api.example.com)

  setup do
    # Requests to this endpoint would be recorded by the running Collector after
    # the test, and its ETS tables with it, are gone.
    handlers =
      for name <- [:phoenix, :phoenix_exception],
          handler <- :telemetry.list_handlers([:phoenix, :router_dispatch]),
          handler.id == {Monitorex.Collector, name},
          do: handler

    Enum.each(handlers, &:telemetry.detach(&1.id))

    on_exit(fn ->
      Enum.each(handlers, &:telemetry.attach(&1.id, &1.event_name, &1.function, &1.config))
    end)

    reset_ets_tables()
    insert_outbound_event()
    insert_inbound_event()
    :ok
  end

  for page <- @pages do
    test "GET #{page} renders and the LiveView connects" do
      conn = get(build_conn(), unquote(page))
      html = html_response(conn, 200)
      assert html =~ "data-phx-main"
      assert html =~ "/dashboard-assets/"

      assert {:ok, view, connected_html} = live(conn)
      assert connected_html != ""
      assert Process.alive?(view.pid)
    end
  end

  test "an unknown page falls back instead of crashing" do
    assert build_conn() |> get("/no_such_page") |> html_response(200) =~ "data-phx-main"
  end

  test "the assets linked from the layout are served" do
    html = build_conn() |> get("/") |> html_response(200)

    assets =
      Regex.scan(~r{(?:href|src)="(/dashboard-assets/[^"]+)"}, html, capture: :all_but_first)

    assert length(assets) >= 2

    for [path] <- assets do
      conn = get(build_conn(), path)
      assert conn.status == 200
      assert byte_size(conn.resp_body) > 0
    end
  end

  test "the JSON API answers" do
    for path <-
          ~w(/api/hosts /api/routes /api/consumers /api/events?direction=outbound /api/health) do
      conn = get(build_conn(), path)
      assert {path, 200} == {path, conn.status}
      assert {:ok, _} = Jason.decode(conn.resp_body)
    end

    assert get(build_conn(), "/api/hosts/unknown.example.com").status == 404
    assert get(build_conn(), "/api/events?status_class[]=x&limit=abc&offset=-1").status == 200
    assert post(build_conn(), "/api/hosts").status == 405
  end

  test "health and exports answer" do
    assert %{"status" => _} =
             build_conn() |> get("/monitorex/health") |> Map.get(:resp_body) |> Jason.decode!()

    json = get(build_conn(), "/export/outbound_recent/json")
    assert json.status == 200
    assert {:ok, [_ | _]} = Jason.decode(json.resp_body)

    csv = get(build_conn(), "/export/outbound_recent/csv")
    assert response_content_type(csv, :csv) =~ "text/csv"
    assert get(build_conn(), "/export/outbound_recent/xml").status == 400
  end
end
