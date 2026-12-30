defmodule Monitorex.Api do
  @moduledoc """
  Response helpers and shared utilities for the Monitorex REST API.

  Provides consistent JSON envelopes, CORS headers, pagination, and
  filter parsing used by `Monitorex.ApiPlug`.
  """

  import Plug.Conn

  @doc """
  Sends a success response with the given data.

  Envelope: `{"ok": true, "data": ...}`
  """
  @spec json_ok(Plug.Conn.t(), term(), keyword()) :: Plug.Conn.t()
  def json_ok(conn, data, opts \\ []) do
    headers = Keyword.get(opts, :headers, [])
    status = Keyword.get(opts, :status, 200)

    conn
    |> merge_resp_headers(headers)
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{ok: true, data: data}))
  end

  @doc """
  Sends an error response.

  Envelope: `{"ok": false, "error": message}`
  """
  @spec json_error(Plug.Conn.t(), String.t(), integer()) :: Plug.Conn.t()
  def json_error(conn, message, status \\ 400) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{ok: false, error: message}))
  end

  @doc """
  Sets CORS headers for cross-origin access.
  """
  @spec set_cors(Plug.Conn.t()) :: Plug.Conn.t()
  def set_cors(conn) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET, OPTIONS")
    |> put_resp_header("access-control-allow-headers", "Content-Type, Authorization")
    |> put_resp_header("access-control-max-age", "86400")
  end

  @doc """
  Parses common query parameters into storage options.

  Supports:
    * `limit` — max results (default: 50, max: 500)
    * `offset` — pagination offset (default: 0)
    * `status` — numeric HTTP status code filter
    * `status_class` — status class atom (success, redirect, client_error, server_error, default)
    * `host` — host filter (for outbound events)
    * `method` — HTTP method filter
    * `consumer` — consumer filter (for inbound events)
    * `route` — route key filter (for inbound events)
    * `direction` — "outbound" or "inbound"
    * `since` — ISO 8601 timestamp (filters events after this time, in epoch microseconds)

  Values that cannot be used, such as `limit=abc` or `host[]=a`, count as absent. An
  unknown `status_class` matches no event.
  """
  @spec parse_filters(map()) :: keyword()
  def parse_filters(params) do
    limit = params |> Map.get("limit") |> parse_int(50) |> min(500) |> max(1)
    offset = params |> Map.get("offset") |> parse_int(0) |> max(0)

    [limit: limit, offset: offset]
    |> maybe_add(params, "host", :host)
    |> maybe_add(params, "consumer", :consumer)
    |> maybe_add(params, "route", :route)
    |> maybe_add_status_class(params)
    |> maybe_add(params, "method", :method)
    |> maybe_add_status(params)
    |> maybe_add_since(params)
  end

  @doc """
  Builds pagination headers for a result set.
  Returns a list of header tuples.
  """
  @spec pagination_headers(integer(), keyword(), integer()) :: [{binary(), binary()}, ...]
  def pagination_headers(total_count, filters, returned_count) do
    limit = Keyword.get(filters, :limit, 50)
    offset = Keyword.get(filters, :offset, 0)

    [
      {"x-total-count", Integer.to_string(total_count)},
      {"x-page-size", Integer.to_string(limit)},
      {"x-page-offset", Integer.to_string(offset)},
      {"x-returned-count", Integer.to_string(returned_count)}
    ]
  end

  @doc """
  Converts an Event struct to a safe API map, removing internal fields.
  """
  @spec event_to_api(Monitorex.Event.t()) :: map()
  def event_to_api(event) do
    %{
      source: event.source,
      direction: event.direction,
      method: event.method,
      host: event.host,
      path: event.path,
      full_url: event.full_url,
      status: event.status,
      status_class: event.status_class,
      duration_ms: event.duration_ms,
      consumer: event.consumer,
      error: event.error,
      timestamp: event.timestamp
    }
  end

  @doc """
  Converts a percentage to a float or returns nil.
  """
  @spec error_rate(term()) :: float() | nil
  def error_rate(nil), do: nil
  def error_rate(rate) when is_number(rate), do: rate
  def error_rate(_), do: nil

  # The largest integer that SQLite can take
  @max_int 0x7FFFFFFFFFFFFFFF

  @doc false
  # Clients choose the value, so it can also be missing, a list, or a map
  @spec parse_int(term(), default) :: integer() | default when default: term()
  def parse_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {number, _rest} -> number |> min(@max_int) |> max(-@max_int)
      :error -> default
    end
  end

  def parse_int(value, _default) when is_integer(value), do: value
  def parse_int(_value, default), do: default

  # ── Private helpers ──

  # A fixed list, because converting query parameters to atoms would let clients
  # fill the atom table. Unknown values become a class that matches no event.
  @status_classes %{
    "success" => :success,
    "redirect" => :redirect,
    "client_error" => :client_error,
    "server_error" => :server_error,
    "default" => :default
  }

  defp maybe_add(opts, params, key, opt_key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> Keyword.put(opts, opt_key, value)
      _absent -> opts
    end
  end

  defp maybe_add_status_class(opts, params) do
    case Map.get(params, "status_class") do
      absent when absent in [nil, ""] -> opts
      value -> Keyword.put(opts, :status_class, Map.get(@status_classes, value, :unknown))
    end
  end

  defp maybe_add_status(opts, params) do
    case params |> Map.get("status") |> parse_int(nil) do
      nil -> opts
      code -> Keyword.put(opts, :status, code)
    end
  end

  defp maybe_add_since(opts, params) do
    with since when is_binary(since) <- Map.get(params, "since"),
         {:ok, datetime, _offset} <- DateTime.from_iso8601(since) do
      Keyword.put(opts, :since, DateTime.to_unix(datetime, :microsecond))
    else
      _absent -> opts
    end
  end
end
