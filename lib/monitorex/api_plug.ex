# Many aliases are required for the REST API dispatch table.
# credo:disable-for-next-line Credo.Check.Refactor.ModuleDependencies
defmodule Monitorex.ApiPlug do
  @moduledoc """
  REST API plug for programmatic access to Monitorex telemetry data.

  Mount inside your router:

      scope "/monitoring/api" do
        forward "/", Monitorex.ApiPlug, []
      end

  If the dashboard is mounted at `/monitoring`, this scope must come before the
  dashboard scope. Otherwise the pages of the dashboard answer `/monitoring/api/hosts`.

  ## Endpoints

  See `Monitorex.Api` or the README for endpoint documentation.
  """

  import Plug.Conn
  alias Monitorex.{Api, Health, Storage}

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    conn = Api.set_cors(conn)

    # Handle CORS preflight
    if conn.method == "OPTIONS" do
      send_resp(conn, 204, "")
    else
      handle_request(conn, conn.method, conn.path_info)
    end
  end

  # ── Route Dispatch ──

  defp handle_request(conn, "GET", path) do
    path_parts = Enum.reject(path, &(&1 == ""))
    dispatch(conn, path_parts)
  end

  defp handle_request(conn, _method, _path) do
    Api.json_error(conn, "Method not allowed. Only GET and OPTIONS are supported.", 405)
  end

  # Dispatch table is inherently complex; splitting would hurt readability.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp dispatch(conn, ["hosts"]) do
    data = Storage.list_hosts()
    Api.json_ok(conn, data)
  end

  defp dispatch(conn, ["hosts" | rest]) do
    host = Enum.join(rest, "/")

    endpoints = Storage.list_endpoints_for_host(host)

    if endpoints == [] do
      Api.json_error(conn, "Host not found", 404)
    else
      # Get the host aggregate
      hosts = Storage.list_hosts()
      host_entry = Enum.find(hosts, %{}, &(&1.host == host))

      data = %{
        host: host,
        requests: host_entry[:requests] || 0,
        errors: host_entry[:errors] || 0,
        error_rate: Api.error_rate(host_entry[:error_rate]),
        avg_latency: host_entry[:avg_latency] || 0.0,
        p50: host_entry[:p50] || 0.0,
        p95: host_entry[:p95] || 0.0,
        p99: host_entry[:p99] || 0.0,
        last_seen: host_entry[:last_seen],
        endpoints: endpoints
      }

      Api.json_ok(conn, data)
    end
  end

  defp dispatch(conn, ["routes"]) do
    data = Storage.list_routes()
    Api.json_ok(conn, data)
  end

  defp dispatch(conn, ["consumers"]) do
    data = Storage.list_consumers()
    Api.json_ok(conn, data)
  end

  defp dispatch(conn, ["events"]) do
    dispatch_events(conn)
  end

  defp dispatch(conn, ["events" | id_parts]) do
    case id_parts |> Enum.join("/") |> Api.parse_int(nil) do
      nil ->
        Api.json_error(conn, "Invalid event ID. Must be a numeric timestamp.", 400)

      timestamp ->
        case Storage.get_event(timestamp) do
          nil -> Api.json_error(conn, "Event not found", 404)
          event -> Api.json_ok(conn, Api.event_to_api(event))
        end
    end
  end

  defp dispatch(conn, ["metrics"]) do
    dispatch_metrics(conn)
  end

  defp dispatch(conn, ["health"]) do
    health = Health.check()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(health))
  end

  defp dispatch(conn, _) do
    Api.json_error(conn, "Not found. See /monitorex/api for available endpoints.", 404)
  end

  defp dispatch_events(conn) do
    filters = Api.parse_filters(conn.params)

    {events, total_count} =
      case Map.get(conn.params, "direction") do
        "inbound" ->
          {Storage.list_recent_inbound(filters), Storage.count_recent_inbound(filters)}

        _ ->
          {Storage.list_recent_outbound(filters), Storage.count_recent_outbound(filters)}
      end

    api_data = Enum.map(events, &Api.event_to_api/1)
    headers = Api.pagination_headers(total_count, filters, length(events))

    Api.json_ok(conn, api_data, headers: headers)
  end

  defp dispatch_metrics(conn) do
    host = Api.parse_filters(conn.params)[:host]
    window_secs = Api.parse_int(Map.get(conn.params, "window"), 300)

    hosts = Storage.list_hosts()
    host_data = build_host_data(hosts, host)
    window = window_stats(host, window_secs)

    data = %{
      hosts_count: length(hosts),
      total_requests: host_data[:requests] || 0,
      total_errors: host_data[:errors] || 0,
      error_rate: Api.error_rate(host_data[:error_rate]),
      avg_latency: host_data[:avg_latency] || 0.0,
      p50: host_data[:p50] || 0.0,
      p95: host_data[:p95] || 0.0,
      p99: host_data[:p99] || 0.0,
      window_seconds: window_secs,
      window_covered_seconds: window.covered_seconds,
      rps: window.rps,
      window_error_rate: window.error_rate,
      window_errors: window.errors,
      window_requests: window.requests
    }

    Api.json_ok(conn, data)
  end

  defp build_host_data(hosts, nil) do
    requests = Enum.reduce(hosts, 0, fn h, acc -> acc + (h.requests || 0) end)
    errors = Enum.reduce(hosts, 0, fn h, acc -> acc + (h.errors || 0) end)

    %{
      requests: requests,
      errors: errors,
      error_rate: if(requests > 0, do: errors / requests),
      avg_latency: compute_aggregate_avg(hosts, :avg_latency, &(&1.requests || 0)),
      p50: compute_aggregate_p(hosts, :p50),
      p95: compute_aggregate_p(hosts, :p95),
      p99: compute_aggregate_p(hosts, :p99)
    }
  end

  defp build_host_data(hosts, host) do
    Enum.find(hosts, %{}, &(&1.host == host))
  end

  defp window_stats(host, window_secs) do
    now = System.system_time(:microsecond)
    # The client chooses the window, and SQLite cannot take every number
    cutoff = (now - window_secs * 1_000_000) |> max(0) |> min(now)
    filters = if host, do: [since: cutoff, host: host], else: [since: cutoff]

    requests = Storage.count_recent_outbound(filters)

    # The classes for which Event.error?/1 is true
    errors =
      Storage.count_recent_outbound([status_class: :client_error] ++ filters) +
        Storage.count_recent_outbound([status_class: :server_error] ++ filters)

    covered_seconds = covered_seconds(window_secs, now, cutoff)

    %{
      requests: requests,
      errors: errors,
      error_rate: if(requests > 0, do: Float.round(errors / requests * 100, 2), else: 0.0),
      covered_seconds: covered_seconds,
      rps: if(covered_seconds > 0, do: Float.round(requests / covered_seconds, 2), else: 0.0)
    }
  end

  # ETS holds the last `:max_recent` events of all hosts. With much traffic these
  # do not go back to the start of the window, and dividing by the whole window
  # would give a rate that is far too low.
  defp covered_seconds(window_secs, now, cutoff) do
    max_recent = Application.get_env(:monitorex, :max_recent, 500)
    stored = Storage.count_recent_outbound()

    with Storage.ETS <- Storage.backend(),
         true <- stored > 0 and stored >= max_recent,
         [%{timestamp: oldest}] when is_integer(oldest) and oldest > cutoff <-
           Storage.list_recent_outbound(limit: 1, offset: stored - 1) do
      max(1, ceil((now - oldest) / 1_000_000))
    else
      _covers_the_window -> window_secs
    end
  end

  # ── Private helpers ──

  defp compute_aggregate_avg(items, key, weight_fn) do
    total_weight = Enum.sum(Enum.map(items, weight_fn))

    if total_weight > 0 do
      sum =
        Enum.reduce(items, 0.0, fn item, acc ->
          acc + (Map.get(item, key) || 0.0) * weight_fn.(item)
        end)

      sum / total_weight
    else
      0.0
    end
  end

  defp compute_aggregate_p(hosts, key) do
    values =
      hosts
      |> Enum.map(&Map.get(&1, key))
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&is_number/1)

    if values == [] do
      0.0
    else
      Enum.sum(values) / length(values)
    end
  end
end
