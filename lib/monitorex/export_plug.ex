defmodule Monitorex.ExportPlug do
  @moduledoc """
  Plug that serves CSV/JSON exports of Monitorex dashboard data.

  ## Route

      GET /export/:page/:format

  Returns a downloadable file with the appropriate Content-Type and
  Content-Disposition headers.

  ## Supported pages

  The names of the pages: `outbound_overview`, `outbound_recent`, `host_detail`,
  `inbound_overview`, `inbound_consumers`, `inbound_recent`, `route_detail`, and
  `timeline`.

  The query string holds what the page shows, as the export buttons send it:

    * `host_detail` needs `host`
    * `route_detail` takes `route`, such as `GET:/users`; without it, all consumers
      are exported
    * `timeline` takes `direction` (default: `outbound`), `search`, `status`, and
      `method`
    * `outbound_overview` takes `node`
    * `outbound_recent` takes `host` and `status_class`
    * `inbound_recent` takes `consumer`, `route`, and `status_class`

  Exports of events hold at most 500 events. A search of the timeline covers the
  whole recent buffer.

  ## Access

  The configured `Monitorex.Resolver` decides, as for the dashboard. Users whom it
  forbids access are redirected to its path. `:read_only` users can export.
  """

  import Plug.Conn

  alias Monitorex.Authentication
  alias Monitorex.ClusterPage
  alias Monitorex.Components.Live.Helpers
  alias Monitorex.Exports
  alias Phoenix.Controller

  @max_events 500

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    case Authentication.access(conn) do
      {:forbidden, path} -> Controller.redirect(conn, to: path)
      access when access in [:all, :read_only] -> export(conn)
    end
  end

  defp export(conn) do
    page = conn.params["page"]
    format = conn.params["format"]

    data = fetch_data(page, Helpers.page_params(conn.params))

    case {data, format} do
      {_, fmt} when fmt not in ["csv", "json"] ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(400, "Invalid format. Use 'csv' or 'json'.\n")

      {[], _} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(404, "No data available for export.\n")

      {data, "csv"} ->
        fields = export_fields_for(page)
        csv = Exports.to_csv(data, fields)
        filename = Exports.filename(page, "csv")

        conn
        |> put_resp_content_type("text/csv")
        |> put_resp_header(
          "content-disposition",
          "attachment; filename=\"#{filename}\""
        )
        |> send_resp(200, csv)

      {data, "json"} ->
        fields = export_fields_for(page)
        json = Exports.to_json(data, fields)
        filename = Exports.filename(page, "json")

        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header(
          "content-disposition",
          "attachment; filename=\"#{filename}\""
        )
        |> send_resp(200, json)
    end
  end

  defp fetch_data("outbound_overview", params) do
    hosts = ClusterPage.list_hosts()
    if node = params[:node], do: Enum.filter(hosts, &(&1.host == node)), else: hosts
  end

  defp fetch_data("outbound_recent", params) do
    ClusterPage.list_recent_outbound(
      host: params[:host],
      status_class: Helpers.parse_status_class(params[:status_class]),
      limit: @max_events
    )
  end

  defp fetch_data("host_detail", %{host: host}) do
    for endpoint <- ClusterPage.list_endpoints_for_host(host) do
      %{requests: requests, errors: errors} = endpoint
      Map.put(endpoint, :error_rate, if(requests > 0, do: errors / requests, else: 0.0))
    end
  end

  defp fetch_data("inbound_overview", _params), do: ClusterPage.list_routes()
  defp fetch_data("inbound_consumers", _params), do: ClusterPage.list_consumers()

  defp fetch_data("inbound_recent", params) do
    ClusterPage.list_recent_inbound(
      consumer: params[:consumer],
      route: params[:route],
      status_class: Helpers.parse_status_class(params[:status_class]),
      limit: @max_events
    )
  end

  defp fetch_data("timeline", params) do
    direction = params[:direction] || "outbound"
    limit = max(@max_events, Helpers.search_limit(direction))

    events =
      case direction do
        "outbound" -> ClusterPage.list_recent_outbound(limit: limit)
        "inbound" -> ClusterPage.list_recent_inbound(limit: limit)
        _unknown -> []
      end

    Helpers.filter_events(events, params)
  end

  defp fetch_data("route_detail", %{route: route}) do
    # The storage raises for a key that is not "METHOD:/path"
    if route =~ ":", do: ClusterPage.list_consumers_for_route(route), else: []
  end

  # Links from before the route was part of the URL
  defp fetch_data("route_detail", _params), do: ClusterPage.list_consumers()

  defp fetch_data(_page, _params), do: []

  defp export_fields_for("outbound_overview"),
    do: [:host, :client, :requests, :errors, :error_rate, :avg_latency, :p50, :p95, :p99]

  defp export_fields_for("outbound_recent"),
    do: [:method, :host, :path, :status, :duration_ms, :timestamp, :source]

  defp export_fields_for("host_detail"),
    do: [:path, :requests, :errors, :error_rate, :avg_latency, :last_seen]

  defp export_fields_for("inbound_overview"),
    do: [:method, :path, :requests, :errors, :error_rate, :avg_latency, :p50, :p95, :p99]

  defp export_fields_for("inbound_consumers"),
    do: [:consumer, :requests, :errors, :total_duration, :avg_latency, :last_seen]

  defp export_fields_for("inbound_recent"),
    do: [:method, :path, :status, :duration_ms, :timestamp, :consumer]

  defp export_fields_for("timeline"),
    do: [:source, :direction, :method, :host, :path, :status, :duration_ms, :timestamp]

  defp export_fields_for("route_detail"),
    do: [:consumer, :requests, :errors, :avg_latency, :last_seen]

  defp export_fields_for(_), do: []
end
