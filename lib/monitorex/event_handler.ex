defmodule Monitorex.EventHandler do
  @moduledoc """
  Handles telemetry events from Tesla, Finch, Req, and Phoenix, transforming them
  into `Monitorex.Event` structs.

  Each handler function follows the `Telemetry` handler callback signature:
  `(event_name, measurements, metadata, config)`.
  """

  alias Monitorex.ConsumerIdentifier
  alias Monitorex.Event
  alias Monitorex.HeaderRedactor
  alias Monitorex.UrlNormalizer
  alias Monitorex.URLRedactor

  @doc """
  Handles a Tesla telemetry event (`[:tesla, :request, :stop]`).

  Parses the metadata and measurements into a `Monitorex.Event` struct with
  source `:tesla` and direction `:outbound`.

  Credentials are removed from the URL via `URLRedactor.redact/1`, and it is
  normalised via `UrlNormalizer.normalize/1`.

  ## Telemetry metadata shape

      %{
        url:  %URI{},
        method: :get | :post | …,
        status: 200,
        pid: pid,
        monotonic_time: integer
      }

  The `dedup_key` is set to `{pid, monotonic_time}` for deduplication.
  """
  @spec handle_tesla_event(
          event_name :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: keyword()
        ) :: Event.t() | nil
  def handle_tesla_event([:tesla, :request, :stop], measurements, metadata, _config) do
    # Support both legacy Tesla telemetry (flat keys) and modern Tesla (env struct)
    {url_str, method, status, req_headers, resp_headers, ts, pid} =
      case metadata do
        %{env: %{url: url, method: m, status: s} = env} ->
          url_str = url_to_string(url)

          {url_str, Event.normalize_method(m), s, redact_headers_from_metadata(env.headers || []),
           redact_headers_from_metadata(env.headers || []),
           metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time(),
           metadata[:pid] || self()}

        %{url: url, method: m, status: s} ->
          url_str = url_to_string(url)

          {url_str, Event.normalize_method(m), s,
           redact_headers_from_metadata(metadata[:req_headers]),
           redact_headers_from_metadata(metadata[:resp_headers]),
           metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time(),
           metadata[:pid] || self()}
      end

    normalized_url = UrlNormalizer.normalize(url_str)
    %URI{host: host, path: path} = URI.parse(normalized_url)

    tag_slow_request(
      %Event{
        source: :tesla,
        direction: :outbound,
        method: method,
        host: host,
        path: path,
        full_url: normalized_url,
        status: status,
        status_class: Event.classify_status(status || 0),
        duration_ms: Event.duration_ms(measurements.duration),
        timestamp: System.system_time(:microsecond),
        dedup_key: {pid, ts},
        request_headers: req_headers,
        response_headers: resp_headers,
        request_body: maybe_store_body(metadata[:request_body], :request),
        response_body: maybe_store_body(metadata[:response_body], :response)
      },
      metadata
    )
  end

  def handle_tesla_event([:tesla, :request, :exception], measurements, metadata, _config) do
    {url_str, method, req_headers, ts, pid} =
      case metadata do
        %{env: %{url: url, method: m} = env} ->
          {url_to_string(url), Event.normalize_method(m),
           redact_headers_from_metadata(env.headers || []),
           metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time(),
           metadata[:pid] || self()}

        %{url: url, method: m} ->
          {url_to_string(url), Event.normalize_method(m),
           redact_headers_from_metadata(metadata[:req_headers]),
           metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time(),
           metadata[:pid] || self()}

        _ ->
          {"unknown", "UNKNOWN", [], System.monotonic_time(), self()}
      end

    normalized_url = if url_str != "unknown", do: UrlNormalizer.normalize(url_str), else: url_str

    tag_slow_request(
      %Event{
        source: :tesla,
        direction: :outbound,
        method: method,
        host: URI.parse(normalized_url).host,
        path: URI.parse(normalized_url).path,
        full_url: normalized_url,
        status: nil,
        status_class: :server_error,
        duration_ms: Event.duration_ms(measurements.duration),
        timestamp: System.system_time(:microsecond),
        dedup_key: {pid, ts},
        error: error_text(metadata[:reason] || metadata[:kind] || "Tesla exception"),
        request_headers: req_headers,
        response_headers: nil
      },
      metadata
    )
  end

  # Catch-all for unexpected Tesla telemetry events
  def handle_tesla_event(_event_name, _measurements, _metadata, _config), do: nil

  @doc """
  Handles a Finch telemetry event (`[:finch, :request, :stop]`).

  Parses the metadata and measurements into a `Monitorex.Event` struct with
  source `:finch` and direction `:outbound`.

  ## Telemetry metadata shape

      %{
        url:  %URI{} | String.t(),
        method: :get | "GET" | …,
        status: 200,
        pid: pid,
        monotonic_time: integer
      }

  The `url` field may be a `URI.t()` struct or a string; both are handled.
  The `method` field may be an atom or string; both are normalised.
  """
  @spec handle_finch_event(
          event_name :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: keyword()
        ) :: Event.t() | nil
  def handle_finch_event([:finch, :request, :stop], measurements, metadata, _config) do
    release_finch_sync_marker()

    {url_str, method, host, path, req_headers, status} =
      case metadata do
        %{request: %{method: m} = req} ->
          # New Finch telemetry format (Finch.Request struct)
          url = build_finch_url(req)

          {url, Event.normalize_method(m), req.host, URI.parse(url).path,
           redact_headers_from_metadata(req.headers || []), extract_finch_status(metadata)}

        %{url: url, method: m, status: s} ->
          # Legacy Finch telemetry format
          url_str = url_to_string(url)
          uri = URI.parse(url_str)

          {url_str, Event.normalize_method(m), Event.extract_host(url), uri.path,
           redact_headers_from_metadata(metadata[:req_headers] || []), s}
      end

    resp_headers =
      redact_headers_from_metadata(
        extract_finch_response(metadata, :headers) || metadata[:resp_headers] || []
      )

    req_body = extract_finch_request_body(metadata) || metadata[:request_body]
    resp_body = extract_finch_response(metadata, :body) || metadata[:response_body]
    error = finch_error(metadata)

    ts = metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time()
    pid = metadata[:pid] || self()

    tag_slow_request(
      %Event{
        source: :finch,
        direction: :outbound,
        method: method,
        host: host,
        path: path,
        full_url: URLRedactor.redact(url_str),
        status: status,
        status_class: if(error, do: :server_error, else: Event.classify_status(status || 0)),
        duration_ms: Event.duration_ms(measurements.duration),
        timestamp: System.system_time(:microsecond),
        dedup_key: {pid, ts},
        request_headers: req_headers,
        response_headers: resp_headers,
        request_body: maybe_store_body(req_body, :request),
        response_body: maybe_store_body(resp_body, :response),
        error: error
      },
      metadata
    )
  end

  def handle_finch_event([:finch, :request, :exception], measurements, metadata, _config) do
    release_finch_sync_marker()

    ts = metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time()
    pid = metadata[:pid] || self()

    case metadata do
      %{request: request} ->
        url_str = build_finch_url(request)

        tag_slow_request(
          %Event{
            source: :finch,
            direction: :outbound,
            method: Event.normalize_method(request.method),
            host: request.host,
            path: URI.parse(url_str).path,
            full_url: URLRedactor.redact(url_str),
            status: nil,
            status_class: :server_error,
            duration_ms: Event.duration_ms(measurements.duration),
            timestamp: System.system_time(:microsecond),
            dedup_key: {pid, ts},
            error: error_text(metadata[:reason] || metadata[:result] || "Finch exception"),
            request_headers: redact_headers_from_metadata(request.headers || []),
            response_headers: nil
          },
          metadata
        )

      _ ->
        %Event{
          source: :finch,
          direction: :outbound,
          method: nil,
          host: nil,
          path: nil,
          full_url: "unknown",
          status: nil,
          status_class: :server_error,
          duration_ms: Event.duration_ms(measurements.duration),
          timestamp: System.system_time(:microsecond),
          dedup_key: {pid, ts},
          error: "Finch exception",
          request_headers: [],
          response_headers: nil,
          slow: false
        }
    end
  end

  # Catch-all for unexpected Finch telemetry events
  def handle_finch_event(_event_name, _measurements, _metadata, _config), do: nil

  @doc """
  Marks the start of a synchronous Finch request in the calling process.

  Finch emits `[:finch, :request, :start]` for `Finch.request/3` and
  `Finch.stream/5`, but not for `Finch.async_request/3`. The marker lets the
  `[:finch, :recv, :stop]` handler distinguish synchronous HTTP/1 requests
  (already handled by `handle_finch_event/4`) from async ones.
  """
  def handle_finch_start_event([:finch, :request, :start], _measurements, _metadata, _config) do
    Process.put(:monitorex_finch_sync, Process.get(:monitorex_finch_sync, 0) + 1)
    :ok
  end

  def handle_finch_start_event(_event_name, _measurements, _metadata, _config), do: :ok

  @doc """
  Captures async Finch/receive events that have no `[:finch, :request, :stop]`
  counterpart (notably `Finch.async_request/3` used by `Req` `into: :self`).

  HTTP/1 receive stops include `:idle_time` in their measurements; HTTP/2
  stops do not. HTTP/2 async requests remain outside this path because Finch
  does not emit a request-level start event for them.
  """
  def handle_finch_recv_event([:finch, :recv, :stop], measurements, metadata, _config) do
    if async_finch_stop?(measurements, metadata),
      do: build_finch_recv_event(measurements, metadata)
  end

  def handle_finch_recv_event([:finch, :recv, :exception], measurements, metadata, _config) do
    if async_finch_exception?(metadata),
      do: build_finch_recv_exception_event(measurements, metadata)
  end

  def handle_finch_recv_event(_event_name, _measurements, _metadata, _config), do: nil

  @doc """
  Records the start of the earliest async HTTP/1 phase so the receive stop can
  report the full request duration instead of only the receive phase.
  """
  def handle_finch_phase_event([:finch, :queue, :start], _measurements, _metadata, _config) do
    if Process.get(:monitorex_finch_sync, 0) == 0 and
         is_nil(Process.get(:monitorex_finch_async_start)) do
      Process.put(:monitorex_finch_async_start, System.monotonic_time())
    end

    :ok
  end

  def handle_finch_phase_event(_event_name, _measurements, _metadata, _config), do: :ok

  defp async_finch_stop?(measurements, metadata) do
    Process.get(:monitorex_finch_sync, 0) == 0 and
      Map.has_key?(measurements, :idle_time) and
      (is_integer(metadata[:status]) or not is_nil(metadata[:error]))
  end

  defp async_finch_exception?(_metadata) do
    Process.get(:monitorex_finch_sync, 0) == 0
  end

  defp async_finch_duration(measurements) do
    case Process.get(:monitorex_finch_async_start) do
      nil ->
        Event.duration_ms(measurements[:duration] || 0)

      start ->
        Process.delete(:monitorex_finch_async_start)
        Event.duration_ms(System.monotonic_time() - start)
    end
  end

  defp release_finch_sync_marker do
    case Process.get(:monitorex_finch_sync, 0) do
      count when count > 1 -> Process.put(:monitorex_finch_sync, count - 1)
      _ -> Process.delete(:monitorex_finch_sync)
    end
  end

  defp finch_error(metadata) do
    case metadata[:result] do
      {:error, reason, _acc} -> error_text(reason)
      {:error, reason} -> error_text(reason)
      _ -> if metadata[:error], do: error_text(metadata[:error]), else: nil
    end
  end

  defp build_finch_recv_event(measurements, metadata) do
    case metadata[:request] do
      %{method: method, host: host} = request ->
        url_str = build_finch_url(request)
        status = metadata[:status]
        error = finch_error(metadata)
        duration_ms = async_finch_duration(measurements)
        ts = System.monotonic_time()
        pid = self()

        tag_slow_request(
          %Event{
            source: :finch,
            direction: :outbound,
            method: Event.normalize_method(method),
            host: host,
            path: url_str && URI.parse(url_str).path,
            full_url: url_str && URLRedactor.redact(url_str),
            status: status,
            status_class: if(error, do: :server_error, else: Event.classify_status(status || 0)),
            duration_ms: duration_ms,
            timestamp: System.system_time(:microsecond),
            dedup_key: {pid, ts},
            request_headers: redact_headers_from_metadata(request.headers || []),
            response_headers: redact_headers_from_metadata(metadata[:headers] || []),
            request_body: nil,
            response_body: nil,
            error: error
          },
          metadata
        )

      _ ->
        nil
    end
  end

  defp build_finch_recv_exception_event(measurements, metadata) do
    case metadata[:request] do
      %{method: method, host: host} = request ->
        url_str = build_finch_url(request)
        duration_ms = async_finch_duration(measurements)
        ts = System.monotonic_time()
        pid = self()

        tag_slow_request(
          %Event{
            source: :finch,
            direction: :outbound,
            method: Event.normalize_method(method),
            host: host,
            path: url_str && URI.parse(url_str).path,
            full_url: (url_str && URLRedactor.redact(url_str)) || "unknown",
            status: nil,
            status_class: :server_error,
            duration_ms: duration_ms,
            timestamp: System.system_time(:microsecond),
            dedup_key: {pid, ts},
            error: error_text(metadata[:reason] || metadata[:error] || "Finch exception"),
            request_headers: redact_headers_from_metadata(request.headers || []),
            response_headers: nil,
            slow: false
          },
          metadata
        )

      _ ->
        nil
    end
  end

  defp build_finch_url(%{scheme: scheme, host: host, port: port, path: path} = req) do
    query = if req.query && req.query != "", do: "?#{req.query}", else: ""
    "#{scheme}://#{host}#{if port != 443 && port != 80, do: ":#{port}"}#{path}#{query}"
  end

  defp build_finch_url(_), do: nil

  defp extract_finch_status(metadata) do
    case metadata[:response] do
      %{status: status} ->
        status

      _ ->
        case metadata[:result] do
          {:ok, {_req, {status, _headers, _body, _trailers}}} when is_integer(status) -> status
          {:ok, {status, _headers, _body, _trailers}} when is_integer(status) -> status
          {:ok, {_req, %{status: status}}} -> status
          {:ok, %{status: status}} -> status
          _ -> metadata[:status]
        end
    end
  end

  # Finch telemetry carries the response as either `metadata[:response]`
  # (a `%Finch.Response{}` struct), `metadata[:result]` (`{:ok, response}` /
  # `{:error, reason}`), or — for the Req adapter — `{:ok, {req, {status,
  # headers, body, trailers}}}`. Extract a field from whichever is present.
  defp extract_finch_response(metadata, field) do
    case metadata[:response] do
      %{} = resp -> Map.get(resp, field)
      _ -> nil
    end ||
      case metadata[:result] do
        {:ok, {_req, {_status, headers, body, _trailers}}} ->
          case field do
            :headers -> headers
            :body -> body
          end

        {:ok, {_status, headers, body, _trailers}} ->
          case field do
            :headers -> headers
            :body -> body
          end

        {:ok, {_req, %{} = resp}} ->
          Map.get(resp, field)

        {:ok, %{} = resp} ->
          Map.get(resp, field)

        _ ->
          nil
      end
  end

  defp extract_finch_request_body(metadata) do
    case metadata[:request] do
      %{body: body} -> body
      _ -> nil
    end
  end

  @doc """
  Handles a Req telemetry event from `req_telemetry` (`[:req, :request, :pipeline, :stop]`).

  Parses the metadata and measurements into a `Monitorex.Event` struct with
  source `:req` and direction `:outbound`.

  ## Telemetry metadata shape (req_telemetry pipeline events)

      %{
        url: %URI{},
        method: :get,
        status: 200,
        resp_headers: [{name, value}],
        error: %RuntimeError{},
        ref: term(),
        metadata: %{}
      }

  Duration is in `measurements.duration` (native time units).
  """
  @spec handle_req_event(
          event_name :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: keyword()
        ) :: Event.t() | nil
  def handle_req_event([:req, :request, :pipeline, :stop], measurements, metadata, _config) do
    url_str = url_to_string(metadata.url)
    method = Event.normalize_method(metadata.method)
    uri = URI.parse(url_str)
    host = uri.host
    path = uri.path

    resp_headers = redact_headers_from_metadata(metadata[:resp_headers] || [])

    normalized_url = UrlNormalizer.normalize(url_str)

    tag_slow_request(
      %Event{
        source: :req,
        direction: :outbound,
        method: method,
        host: host,
        path: path,
        full_url: normalized_url,
        status: metadata.status,
        status_class: Event.classify_status(metadata.status || 0),
        duration_ms: Event.duration_ms(measurements.duration),
        timestamp: System.system_time(:microsecond),
        response_headers: resp_headers
      },
      metadata
    )
  end

  def handle_req_event([:req, :request, :pipeline, :error], measurements, metadata, _config) do
    url_str = url_to_string(metadata.url)
    method = Event.normalize_method(metadata.method)
    uri = URI.parse(url_str)

    tag_slow_request(
      %Event{
        source: :req,
        direction: :outbound,
        method: method,
        host: uri.host,
        path: uri.path,
        full_url: url_str,
        status: nil,
        status_class: :server_error,
        duration_ms: Event.duration_ms(measurements.duration),
        timestamp: System.system_time(:microsecond),
        request_headers: redact_headers_from_metadata(metadata[:headers] || []),
        response_headers: nil,
        error: error_text(metadata[:error] || "Req exception")
      },
      metadata
    )
  end

  # Catch-all for unexpected Req telemetry events
  def handle_req_event(_event_name, _measurements, _metadata, _config), do: nil

  @doc """
  Handles a Phoenix telemetry event (`[:phoenix, :router_dispatch, :stop]`).

  Parses the metadata and measurements into a `Monitorex.Event` struct with
  source `:phoenix` and direction `:inbound`.

  The consumer is extracted via `ConsumerIdentifier.identify/1`.

  If the application config key `:inbound_path_prefixes` is set to a list of
  path prefixes, only requests whose path starts with one of the prefixes
  produce an event.  Returns `nil` (i.e. the event is filtered) when no
  prefix matches.

  ## Telemetry metadata shape

      %{
        conn: %Plug.Conn{}
      }

  """
  @spec handle_phoenix_event(
          event_name :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: keyword()
        ) :: Event.t() | nil
  def handle_phoenix_event([:phoenix, :router_dispatch, :stop], measurements, metadata, _config) do
    conn = metadata.conn
    path = conn.request_path

    inbound_path_prefixes = Application.get_env(:monitorex, :inbound_path_prefixes, nil)

    if accepts_path?(path, inbound_path_prefixes) do
      req_headers = redact_headers_from_metadata(conn.req_headers)
      resp_headers = redact_headers_from_metadata(conn.resp_headers)

      tag_slow_request(
        %Event{
          source: :phoenix,
          direction: :inbound,
          method: conn.method,
          host: conn.host,
          path: path,
          full_url: conn.request_path,
          status: conn.status,
          status_class: Event.classify_status(conn.status),
          duration_ms: Event.duration_ms(measurements.duration),
          consumer: ConsumerIdentifier.identify(conn),
          timestamp: System.system_time(:microsecond),
          dedup_key: {self(), System.monotonic_time()},
          request_headers: req_headers,
          response_headers: resp_headers,
          request_body: maybe_store_body(metadata[:request_body], :request),
          response_body: maybe_store_body(metadata[:response_body], :response)
        },
        metadata
      )
    end
  end

  # Catch-all for unexpected Phoenix telemetry events
  def handle_phoenix_event(_event_name, _measurements, _metadata, _config), do: nil

  # ── private helpers ──

  defp redact_headers_from_metadata(nil), do: nil
  defp redact_headers_from_metadata([]), do: []

  defp redact_headers_from_metadata(headers) when is_list(headers) do
    headers |> HeaderRedactor.redact_headers() |> redact_header_urls()
  end

  defp redact_headers_from_metadata(headers) when is_map(headers) do
    headers
    |> Enum.flat_map(fn {name, values} when is_list(values) ->
      Enum.map(values, &{name, &1})
    end)
    |> redact_headers_from_metadata()
  end

  # Headers such as `location` and `referer` hold URLs
  defp redact_header_urls(headers) do
    Enum.map(headers, fn {name, value} ->
      if is_binary(value) and String.contains?(value, ["=", "@"]),
        do: {name, URLRedactor.redact_text(value)},
        else: {name, value}
    end)
  end

  defp maybe_store_body(body, _direction) when is_nil(body), do: nil

  defp maybe_store_body(body, direction) when not is_binary(body) do
    maybe_store_body(to_binary(body), direction)
  end

  defp maybe_store_body(body, :request) do
    if Application.get_env(:monitorex, :store_request_body, false), do: body, else: nil
  end

  defp maybe_store_body(body, :response) do
    if Application.get_env(:monitorex, :store_response_body, false), do: body, else: nil
  end

  defp to_binary(body) when is_list(body), do: IO.iodata_to_binary(body)
  defp to_binary(_), do: nil

  # Errors can quote the URL of the request
  defp error_text(reason), do: reason |> inspect() |> URLRedactor.redact_text()

  # Converts a URI struct or string URL to a string without credentials. They are
  # removed first, because the host and the path of the event come from it: without
  # a scheme, "user:password@host" is parsed as a path.
  defp url_to_string(%URI{} = uri), do: uri |> URI.to_string() |> URLRedactor.redact()
  defp url_to_string(url) when is_binary(url), do: URLRedactor.redact(url)

  defp accepts_path?(_path, nil), do: true

  defp accepts_path?(path, prefixes) when is_list(prefixes) do
    Enum.any?(prefixes, &String.starts_with?(path, &1))
  end

  @doc """
  Post-processes an Event to tag it as slow if its duration exceeds the threshold.

  When a request is slow, full request/response bodies are captured even if
  body storage is globally disabled. This provides debugging data for slow
  requests without the memory overhead of storing all bodies.

  The threshold is configured via:

      config :monitorex, :slow_request_threshold_ms, 2_000

  Set to `nil` or `0` to disable slow request tracing.

  ## Returns

  Modified `%Event{}` with `:slow` set and bodies populated (if applicable).
  """
  @spec tag_slow_request(Monitorex.Event.t() | nil, any()) :: Monitorex.Event.t() | nil
  def tag_slow_request(event, metadata \\ %{})

  def tag_slow_request(nil, _metadata), do: nil

  def tag_slow_request(%Monitorex.Event{} = event, metadata) when not is_map(metadata) do
    tag_slow_request(event, %{})
  end

  def tag_slow_request(%Monitorex.Event{} = event, metadata) do
    threshold = Application.get_env(:monitorex, :slow_request_threshold_ms, 2_000)

    if threshold && threshold > 0 && event.duration_ms && event.duration_ms >= threshold do
      req_body =
        metadata[:request_body] || metadata[:req_body] || extract_finch_request_body(metadata)

      resp_body =
        metadata[:response_body] || metadata[:resp_body] ||
          extract_finch_response(metadata, :body)

      max_bytes = Application.get_env(:monitorex, :max_body_bytes, 10_000)

      %{
        event
        | slow: true,
          request_body: truncate_body(req_body, max_bytes),
          response_body: truncate_body(resp_body, max_bytes)
      }
    else
      %{event | slow: false}
    end
  end

  defp truncate_body(nil, _max), do: nil
  defp truncate_body(body, max) when not is_binary(body), do: truncate_body(to_binary(body), max)
  defp truncate_body(body, max) when is_binary(body) and byte_size(body) <= max, do: body

  defp truncate_body(body, max) when is_binary(body) do
    <<trimmed::binary-size(^max), _rest::binary>> = body
    trimmed <> "\n[truncated]"
  end
end
