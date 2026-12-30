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

  The request headers and body come from the start event, see
  `handle_tesla_start_event/4`. A request that failed without a response counts
  as an error.

  With `config :monitorex, :clients, [:tesla, :finch]`, this returns `nil` when
  `handle_finch_event/4` has already recorded the request.

  ## Telemetry metadata shape

      %{
        env: %Tesla.Env{},
        error: reason
      }

  or, in old versions of Tesla:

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
    call = pop_tesla_call()
    error = metadata[:error] && tesla_error_text(metadata[:error])

    # Support both legacy Tesla telemetry (flat keys) and modern Tesla (env struct)
    {url, method, status, req_headers, resp_headers, resp_body} =
      case metadata do
        %{env: %{url: url, method: m, status: s} = env} ->
          # The env is the response, or the request when there was no response
          if error,
            do: {url, m, nil, call[:headers] || env.headers, nil, nil},
            else: {url, m, s, call[:headers], env.headers || [], Map.get(env, :body)}

        %{url: url, method: m, status: s} ->
          {url, m, s, metadata[:req_headers], metadata[:resp_headers], nil}
      end

    normalized_url = url |> url_to_string() |> UrlNormalizer.normalize()
    %URI{host: host, path: path} = URI.parse(normalized_url)
    metadata = put_bodies(metadata, call[:body], resp_body)

    %Event{
      source: :tesla,
      direction: :outbound,
      method: Event.normalize_method(method),
      host: host,
      path: path,
      full_url: normalized_url,
      status: status,
      status_class: if(error, do: :server_error, else: Event.classify_status(status || 0)),
      duration_ms: Event.duration_ms(measurements.duration),
      timestamp: System.system_time(:microsecond),
      dedup_key: dedup_key(measurements, metadata),
      error: error,
      request_headers: redact_headers_from_metadata(req_headers),
      response_headers: redact_headers_from_metadata(resp_headers),
      request_body: maybe_store_body(metadata[:request_body], :request),
      response_body: maybe_store_body(metadata[:response_body], :response)
    }
    |> unless_recorded_by_finch(call)
    |> tag_slow_request(metadata)
  end

  def handle_tesla_event([:tesla, :request, :exception], measurements, metadata, _config) do
    call = pop_tesla_call()

    {url_str, method, req_headers} =
      case metadata do
        %{env: %{url: url, method: m} = env} ->
          {url_to_string(url), Event.normalize_method(m), env.headers || []}

        %{url: url, method: m} ->
          {url_to_string(url), Event.normalize_method(m), metadata[:req_headers]}

        _ ->
          {"unknown", "UNKNOWN", []}
      end

    normalized_url = if url_str != "unknown", do: UrlNormalizer.normalize(url_str), else: url_str
    metadata = put_bodies(metadata, call[:body], nil)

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
      dedup_key: dedup_key(measurements, metadata),
      error: error_text(metadata[:reason] || metadata[:kind] || "Tesla exception"),
      request_headers: redact_headers_from_metadata(req_headers),
      response_headers: nil,
      request_body: maybe_store_body(metadata[:request_body], :request)
    }
    |> unless_recorded_by_finch(call)
    |> tag_slow_request(metadata)
  end

  # Catch-all for unexpected Tesla telemetry events
  def handle_tesla_event(_event_name, _measurements, _metadata, _config), do: nil

  @doc """
  Remembers a Tesla request that starts, in the calling process.

  The stop event only has the response, so the request headers and body are kept
  from here. `handle_finch_event/4` notes the hosts of the Finch requests that
  are made until the stop event, so that a request of Tesla on Finch is recorded
  once.
  """
  def handle_tesla_start_event([:tesla, :request, :start], _measurements, metadata, _config) do
    env = metadata[:env] || %{}

    call = %{
      url: Map.get(env, :url),
      method: Map.get(env, :method),
      headers: Map.get(env, :headers) || [],
      body: Map.get(env, :body),
      finch_hosts: []
    }

    # A middleware can make Tesla requests of its own
    Process.put(:monitorex_tesla_calls, [call | Process.get(:monitorex_tesla_calls, [])])
    :ok
  end

  def handle_tesla_start_event(_event_name, _measurements, _metadata, _config), do: :ok

  defp pop_tesla_call do
    case Process.get(:monitorex_tesla_calls, []) do
      [] ->
        nil

      [call] ->
        Process.delete(:monitorex_tesla_calls)
        call

      [call | outer] ->
        Process.put(:monitorex_tesla_calls, outer)
        call
    end
  end

  # ── Tesla on Finch ──
  #
  # The Finch event is the one that is kept: it comes first, and has the complete
  # URL and headers. Tesla reports the URL without the parts that a middleware adds
  # later if the request fails, so its host can be missing.

  defp unless_recorded_by_finch(event, %{finch_hosts: [_ | _] = hosts}) do
    if dedup_clients?() and (is_nil(event.host) or event.host in hosts), do: nil, else: event
  end

  defp unless_recorded_by_finch(event, _call), do: event

  defp note_finch_host(%Event{host: host} = event) do
    with [call | outer] <- Process.get(:monitorex_tesla_calls, []) do
      call = %{call | finch_hosts: [host | call.finch_hosts]}
      Process.put(:monitorex_tesla_calls, [call | outer])
    end

    event
  end

  # With `response: :stream`, Tesla runs Finch in a task and returns before the task
  # has finished, so here the Tesla event is the one that is kept.
  defp streamed_by_tesla?(%{method: method, host: host, path: path}) do
    with true <- dedup_clients?(),
         [caller | _] when is_pid(caller) <- Process.get(:"$callers"),
         %{url: url} = call when not is_nil(url) <- tesla_call_of(caller) do
      uri = url |> url_to_string() |> URI.parse()

      Event.normalize_method(call.method) == Event.normalize_method(method) and
        uri.host in [nil, host] and String.ends_with?(path || "", uri.path || "")
    else
      _ -> false
    end
  end

  defp streamed_by_tesla?(_request), do: false

  defp tesla_call_of(pid) do
    case :erlang.process_info(pid, {:dictionary, :monitorex_tesla_calls}) do
      {{:dictionary, :monitorex_tesla_calls}, [call | _]} -> call
      _ -> nil
    end
  rescue
    # The process is on another node, or OTP is older than 26.2
    ArgumentError -> nil
  end

  defp dedup_clients? do
    clients = Application.get_env(:monitorex, :clients, [])
    :tesla in clients and :finch in clients
  end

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
  def handle_finch_event([:finch, :request, name], measurements, metadata, _config)
      when name in [:stop, :exception] do
    release_finch_sync_marker()
    received = Process.delete(:monitorex_finch_response)

    if Process.delete(:monitorex_finch_streamed_by_tesla) do
      nil
    else
      name
      |> build_finch_event(measurements, metadata, received)
      |> note_finch_host()
      |> tag_slow_request(metadata)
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
  def handle_finch_start_event([:finch, :request, :start], _measurements, metadata, _config) do
    Process.put(:monitorex_finch_sync, Process.get(:monitorex_finch_sync, 0) + 1)
    # The response of an earlier request
    Process.delete(:monitorex_finch_response)

    if streamed_by_tesla?(metadata[:request]),
      do: Process.put(:monitorex_finch_streamed_by_tesla, true)

    :ok
  end

  def handle_finch_start_event(_event_name, _measurements, _metadata, _config), do: :ok

  @doc """
  Captures async Finch/receive events that have no `[:finch, :request, :stop]`
  counterpart (notably `Finch.async_request/3` used by `Req` `into: :self`).

  HTTP/1 receive stops include `:idle_time` in their measurements; HTTP/2
  stops do not. HTTP/2 async requests remain outside this path because Finch
  does not emit a request-level start event for them.

  For synchronous HTTP/1 requests, the status and the headers are kept for
  `handle_finch_event/4`: with `Finch.stream/5`, the caller decides what the
  result looks like.
  """
  def handle_finch_recv_event([:finch, :recv, :stop], measurements, metadata, _config) do
    if async_finch_stop?(measurements, metadata),
      do: build_finch_recv_event(measurements, metadata),
      else: keep_finch_response(metadata)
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

  defp keep_finch_response(%{status: status} = metadata) when is_integer(status) do
    if Process.get(:monitorex_finch_sync, 0) > 0 do
      response = %{status: status, headers: metadata[:headers] || []}
      Process.put(:monitorex_finch_response, response)
    end

    nil
  end

  defp keep_finch_response(_metadata), do: nil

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

  defp build_finch_event(:stop, measurements, metadata, received) do
    {url_str, method, host, req_headers, result_status} =
      case metadata do
        %{request: %{method: m} = req} ->
          # New Finch telemetry format (Finch.Request struct)
          {build_finch_url(req), m, req.host, req.headers, extract_finch_status(metadata)}

        %{url: url, method: m, status: s} ->
          # Legacy Finch telemetry format
          {url_to_string(url), m, Event.extract_host(url), metadata[:req_headers], s}
      end

    error = finch_error(metadata)
    # What Finch received is more reliable than the result, which can be any
    # accumulator of the caller
    received = if is_nil(error) && received, do: received, else: %{}

    resp_headers =
      received[:headers] || extract_finch_response(metadata, :headers) || metadata[:resp_headers]

    req_body = extract_finch_request_body(metadata) || metadata[:request_body]
    resp_body = extract_finch_response(metadata, :body) || metadata[:response_body]
    status = received[:status] || result_status

    %Event{
      source: :finch,
      direction: :outbound,
      method: Event.normalize_method(method),
      host: host,
      path: normalized_path(url_str),
      full_url: URLRedactor.redact(url_str),
      status: status,
      status_class: if(error, do: :server_error, else: Event.classify_status(status || 0)),
      duration_ms: Event.duration_ms(measurements.duration),
      timestamp: System.system_time(:microsecond),
      dedup_key: dedup_key(measurements, metadata),
      request_headers: redact_headers_from_metadata(req_headers || []),
      response_headers: redact_headers_from_metadata(resp_headers || []),
      request_body: maybe_store_body(req_body, :request),
      response_body: maybe_store_body(resp_body, :response),
      error: error
    }
  end

  defp build_finch_event(:exception, measurements, metadata, _received) do
    event = %Event{
      source: :finch,
      direction: :outbound,
      full_url: "unknown",
      status_class: :server_error,
      duration_ms: Event.duration_ms(measurements.duration),
      timestamp: System.system_time(:microsecond),
      dedup_key: dedup_key(measurements, metadata),
      error: "Finch exception",
      request_headers: []
    }

    case metadata do
      %{request: request} ->
        url_str = build_finch_url(request)

        %{
          event
          | method: Event.normalize_method(request.method),
            host: request.host,
            path: normalized_path(url_str),
            full_url: URLRedactor.redact(url_str),
            error: error_text(metadata[:reason] || metadata[:result] || "Finch exception"),
            request_headers: redact_headers_from_metadata(request.headers || [])
        }

      _ ->
        event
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
            path: normalized_path(url_str),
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
            path: normalized_path(url_str),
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
        # A status that is not an integer comes from an accumulator of the caller
        case metadata[:result] do
          {:ok, {_req, {status, _headers, _body, _trailers}}} when is_integer(status) -> status
          {:ok, {status, _headers, _body, _trailers}} when is_integer(status) -> status
          {:ok, {_req, {_collector, %{status: status}}}} when is_integer(status) -> status
          {:ok, {_req, %{status: status}}} when is_integer(status) -> status
          {:ok, %{status: status}} when is_integer(status) -> status
          _ -> metadata[:status]
        end
    end
  end

  # Finch telemetry carries the response as either `metadata[:response]`
  # (a `%Finch.Response{}` struct), `metadata[:result]` (`{:ok, response}` /
  # `{:error, reason}`), or — for the Req adapter — `{:ok, {req, {status,
  # headers, body, trailers}}}`, `{:ok, {req, response}}` with `into: fun`, and
  # `{:ok, {req, {collector, response}}}` with `into: collectable`. Extract a field
  # from whichever is present.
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

        # The body went into the collectable
        {:ok, {_req, {_collector, %{status: _} = resp}}} ->
          if field == :headers, do: Map.get(resp, :headers)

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

    resp_headers = redact_headers_from_metadata(metadata[:resp_headers] || [])

    normalized_url = UrlNormalizer.normalize(url_str)

    tag_slow_request(
      %Event{
        source: :req,
        direction: :outbound,
        method: method,
        host: host,
        path: normalized_path(url_str),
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
        path: normalized_path(url_str),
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
  Handles a Phoenix telemetry event (`[:phoenix, :router_dispatch, :stop]` or
  `[:phoenix, :router_dispatch, :exception]`).

  Parses the metadata and measurements into a `Monitorex.Event` struct with
  source `:phoenix` and direction `:inbound`.

  The consumer is extracted via `ConsumerIdentifier.identify/1`.

  A request that raises gets the status that `Plug.Exception` gives to the
  exception, which is the one that Phoenix sends. An exit or a throw is a 500.
  Phoenix emits no event when a plug in a pipeline of the router raises, or when no
  route matches. The error of the event is the name of the exception.

  If the application config key `:inbound_path_prefixes` is set to a list of
  path prefixes, only requests whose path starts with one of the prefixes
  produce an event.  Returns `nil` (i.e. the event is filtered) when no
  prefix matches.

  Also returns `nil` for a forwarded route whose router has already recorded the
  request, see `handle_phoenix_start_event/4`.

  Phoenix does not keep the bodies of a request, so the event has none.

  ## Telemetry metadata shape

      %{
        conn: %Plug.Conn{},
        kind: :error | :exit | :throw,
        reason: term()
      }

  """
  @spec handle_phoenix_event(
          event_name :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: keyword()
        ) :: Event.t() | nil
  def handle_phoenix_event([:phoenix, :router_dispatch, name], measurements, metadata, _config)
      when name in [:stop, :exception] do
    conn = metadata.conn
    inbound_path_prefixes = Application.get_env(:monitorex, :inbound_path_prefixes, nil)

    if accepts_path?(conn.request_path, inbound_path_prefixes) and
         not recorded_by_inner_router?(metadata) do
      Process.put(:monitorex_phoenix_recorded, true)

      name
      |> build_phoenix_event(measurements, metadata)
      |> tag_slow_request(metadata)
    end
  end

  # Catch-all for unexpected Phoenix telemetry events
  def handle_phoenix_event(_event_name, _measurements, _metadata, _config), do: nil

  @doc """
  Notes the start of a dispatch by a Phoenix router, in the calling process.

  With `forward "/admin", AdminRouter`, both routers emit events for the same
  request. The inner one finishes first and is recorded. The outer one is only
  recorded if no inner router did it, because the route leads to another plug, or
  because the inner router found no route or failed in a pipeline.
  """
  def handle_phoenix_start_event(
        [:phoenix, :router_dispatch, :start],
        _measurements,
        _metadata,
        _config
      ) do
    # Left by an earlier request on the same connection
    Process.delete(:monitorex_phoenix_recorded)
    :ok
  end

  def handle_phoenix_start_event(_event_name, _measurements, _metadata, _config), do: :ok

  defp recorded_by_inner_router?(metadata) do
    is_map_key(metadata, :forward) and Process.get(:monitorex_phoenix_recorded, false)
  end

  defp build_phoenix_event(name, measurements, %{conn: conn} = metadata) do
    {status, resp_headers, error} =
      case name do
        :stop -> {conn.status, conn.resp_headers, nil}
        :exception -> phoenix_exception(metadata)
      end

    %Event{
      source: :phoenix,
      direction: :inbound,
      method: conn.method,
      host: conn.host,
      path: conn.request_path,
      full_url: conn.request_path,
      status: status,
      status_class: Event.classify_status(status),
      duration_ms: Event.duration_ms(measurements.duration),
      consumer: ConsumerIdentifier.identify(conn),
      timestamp: System.system_time(:microsecond),
      dedup_key: {self(), System.monotonic_time()},
      error: error,
      request_headers: redact_headers_from_metadata(conn.req_headers),
      response_headers: redact_headers_from_metadata(resp_headers),
      request_body: maybe_store_body(metadata[:request_body], :request),
      response_body: maybe_store_body(metadata[:response_body], :response)
    }
  end

  defp phoenix_exception(metadata) do
    reason =
      case metadata[:reason] do
        %Plug.Conn.WrapperError{reason: reason} -> reason
        reason -> reason
      end

    # Only the name, because the message can quote the parameters of the request
    if metadata[:kind] in [nil, :error] do
      name = inspect(Exception.normalize(:error, reason).__struct__)
      {Plug.Exception.status(reason), nil, name}
    else
      {500, nil, to_string(metadata.kind)}
    end
  end

  # ── private helpers ──

  defp dedup_key(measurements, metadata) do
    ts = metadata[:monotonic_time] || measurements[:monotonic_time] || System.monotonic_time()
    {metadata[:pid] || self(), ts}
  end

  defp put_bodies(metadata, request_body, response_body) do
    Map.merge(%{request_body: request_body, response_body: response_body}, metadata)
  end

  # The key of the endpoint in the statistics. The full URL keeps the real path.
  defp normalized_path(nil), do: nil
  defp normalized_path(url), do: url |> UrlNormalizer.normalize() |> URI.parse() |> Map.get(:path)

  defp redact_headers_from_metadata(nil), do: nil

  defp redact_headers_from_metadata(headers) when is_list(headers) or is_map(headers) do
    headers
    |> Enum.flat_map(&header_values/1)
    |> HeaderRedactor.redact_headers()
    |> redact_header_urls()
  end

  defp redact_headers_from_metadata(_not_headers), do: []

  # The result of `Finch.stream/5` is an accumulator of the caller, which can have
  # anything under the key `:headers`
  defp header_values({name, values}) when (is_binary(name) or is_atom(name)) and is_list(values),
    do: for(value <- values, is_binary(value), do: {name, value})

  defp header_values({name, value})
       when (is_binary(name) or is_atom(name)) and (is_binary(value) or is_number(value)),
       do: [{name, to_string(value)}]

  defp header_values(_not_a_header), do: []

  # Headers such as `location` and `referer` hold URLs
  defp redact_header_urls(headers) do
    Enum.map(headers, fn {name, value} ->
      if is_binary(value) and String.contains?(value, ["=", "@"]),
        do: {name, URLRedactor.redact_text(value)},
        else: {name, value}
    end)
  end

  defp maybe_store_body(nil, _direction), do: nil

  defp maybe_store_body(body, direction) do
    if store_body?(direction), do: to_binary(body), else: nil
  end

  defp store_body?(:request), do: Application.get_env(:monitorex, :store_request_body, false)
  defp store_body?(:response), do: Application.get_env(:monitorex, :store_response_body, false)

  defp to_binary(body) when is_binary(body), do: body

  defp to_binary(body) when is_list(body) do
    IO.iodata_to_binary(body)
  rescue
    # A list of decoded items
    ArgumentError -> nil
  end

  defp to_binary(_), do: nil

  # The error of a middleware can hold the request or the response, so only names and
  # simple values are kept
  defp tesla_error_text(%{__exception__: true, reason: reason} = error) when is_atom(reason),
    do: "#{inspect(error.__struct__)}: #{inspect(reason)}"

  defp tesla_error_text(%module{}), do: inspect(module)

  defp tesla_error_text(error) when is_tuple(error),
    do: "{" <> (error |> Tuple.to_list() |> Enum.map_join(", ", &tesla_error_text/1)) <> "}"

  defp tesla_error_text(error) when is_atom(error) or is_binary(error) or is_number(error),
    do: error_text(error)

  defp tesla_error_text(_error), do: "Tesla error"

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
