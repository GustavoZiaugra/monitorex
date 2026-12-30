defmodule Monitorex.BrowserClient do
  @moduledoc """
  Does what a browser does with a dashboard page, over TCP: requests the page,
  keeps the session cookie, opens the LiveView WebSocket with the CSRF token of
  the page and joins. Requests are written byte by byte, so tests can also send
  what a normal HTTP client refuses to send.
  """

  @timeout 5_000

  @doc "Sends a GET request and returns `%{status, headers, cookie, body}`."
  def get(port, path, cookie \\ nil), do: request(port, "GET", path, cookie: cookie)

  @doc """
  Sends one request. `method`, `path` and `:headers` are written as they are.

  The `cookie` of the result is the cookie of the response, or else the one that
  was sent, as in a browser.
  """
  def request(port, method, path, opts \\ []) do
    body = Keyword.get(opts, :body, "")
    cookie = opts[:cookie]

    headers =
      [{"host", "127.0.0.1"}, {"connection", "close"}] ++
        if(cookie, do: [{"cookie", cookie}], else: []) ++
        if(body == "", do: [], else: [{"content-length", "#{byte_size(body)}"}]) ++
        Keyword.get(opts, :headers, [])

    socket = connect(port)
    lines = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)
    :ok = :gen_tcp.send(socket, [method, " ", path, " HTTP/1.1\r\n", lines, "\r\n", body])
    {status, response_headers, rest} = read_head(socket, "")
    response_body = read_until_closed(socket, rest)
    :ok = :gen_tcp.close(socket)

    %{
      status: status,
      headers: response_headers,
      body: response_body,
      cookie: response_cookie(response_headers) || cookie
    }
  end

  @doc """
  Opens `path`, connects the LiveView socket and joins.

  Returns `{:ok, view}` or `{:error, reason}`, where reason is the reply of the
  server, for example `%{"reason" => "stale"}`.

  Options: `:cookie` for the page request; `:socket_cookie` and `:csrf_token` to
  replace what the socket request would send.
  """
  def join(port, path, opts \\ []) do
    page = get(port, path, opts[:cookie])
    200 = page.status

    [_, topic] = Regex.run(~r/id="(phx-[^"]+)"/, page.body)
    [_, session] = Regex.run(~r/data-phx-session="([^"]+)"/, page.body)
    [_, static] = Regex.run(~r/data-phx-static="([^"]*)"/, page.body)
    [_, page_token] = Regex.run(~r/name="csrf-token" content="([^"]+)"/, page.body)

    csrf_token = Keyword.get(opts, :csrf_token, page_token)
    cookie = Keyword.get(opts, :socket_cookie, page.cookie)
    socket = open_websocket(port, csrf_token, cookie)
    view = %{socket: socket, topic: "lv:" <> topic, html: page.body}

    payload = %{
      url: "http://127.0.0.1:#{port}#{path}",
      params: %{_csrf_token: csrf_token, _mounts: 0},
      session: session,
      static: static
    }

    case push(view, "phx_join", payload) do
      %{"status" => "ok", "response" => response} -> {:ok, Map.put(view, :rendered, response)}
      %{"status" => "error", "response" => reason} -> {:error, reason}
      :closed -> {:error, :closed}
    end
  end

  @doc "Sends a click event to the page component, whatever the page shows."
  def click(view, event, value) do
    push(view, "event", %{type: "click", event: event, value: value, cid: 1})
  end

  @doc """
  Waits until the server sends `event` without being asked, and returns its
  payload as JSON text.
  """
  def await_push(%{socket: socket} = view, event, timeout) do
    case read_frame(socket, timeout) do
      {:ok, data} ->
        case Jason.decode!(data) do
          [_join_ref, nil, _topic, ^event, payload] -> Jason.encode!(payload)
          _other -> await_push(view, event, timeout)
        end

      :closed ->
        raise "no #{event} within #{timeout} ms"
    end
  end

  defp open_websocket(port, csrf_token, cookie) do
    socket = connect(port)
    query = URI.encode_query(vsn: "2.0.0", _csrf_token: csrf_token)

    :ok =
      :gen_tcp.send(socket, [
        "GET /live/websocket?#{query} HTTP/1.1\r\nhost: 127.0.0.1\r\n",
        if(cookie, do: ["cookie: ", cookie, "\r\n"], else: []),
        "upgrade: websocket\r\nconnection: upgrade\r\nsec-websocket-version: 13\r\n",
        "sec-websocket-key: #{Base.encode64("0123456789abcdef")}\r\n\r\n"
      ])

    {101, _headers, ""} = read_head(socket, "")
    socket
  end

  defp push(%{socket: socket, topic: topic}, event, payload) do
    ref = Integer.to_string(System.unique_integer([:positive]))
    data = Jason.encode!(["1", ref, topic, event, payload])

    # Client frames are masked; with an all-zero mask the data stays as it is
    length =
      case byte_size(data) do
        size when size < 126 -> <<1::1, size::7>>
        size when size < 65_536 -> <<1::1, 126::7, size::16>>
        size -> <<1::1, 127::7, size::64>>
      end

    :ok = :gen_tcp.send(socket, [<<0x81>>, length, <<0::32>>, data])
    await_reply(socket, ref)
  end

  defp await_reply(socket, ref) do
    with {:ok, data} <- read_frame(socket) do
      case Jason.decode!(data) do
        [_join_ref, ^ref, _topic, "phx_reply", reply] ->
          reply

        [_join_ref, _ref, _topic, event, _payload] when event in ~w(phx_error phx_close) ->
          :closed

        _other ->
          await_reply(socket, ref)
      end
    end
  end

  defp read_frame(socket, timeout \\ @timeout) do
    case :gen_tcp.recv(socket, 2, timeout) do
      {:ok, <<1::1, 0::3, 1::4, 0::1, length::7>>} -> read_payload(socket, length)
      _closed -> :closed
    end
  end

  defp read_payload(socket, 126) do
    {:ok, <<length::16>>} = :gen_tcp.recv(socket, 2, @timeout)
    :gen_tcp.recv(socket, length, @timeout)
  end

  defp read_payload(socket, 127) do
    {:ok, <<length::64>>} = :gen_tcp.recv(socket, 8, @timeout)
    :gen_tcp.recv(socket, length, @timeout)
  end

  defp read_payload(socket, length), do: :gen_tcp.recv(socket, length, @timeout)

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    socket
  end

  defp read_head(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        ["HTTP/1.1 " <> <<status::binary-size(3), _::binary>> | lines] =
          String.split(head, "\r\n")

        headers = Enum.map(lines, &List.to_tuple(String.split(&1, ": ", parts: 2)))
        {String.to_integer(status), headers, rest}

      [_incomplete] ->
        # One byte at a time, so nothing of a following WebSocket frame is lost
        {:ok, data} = :gen_tcp.recv(socket, 1, @timeout)
        read_head(socket, acc <> data)
    end
  end

  defp read_until_closed(socket, acc) do
    case :gen_tcp.recv(socket, 0, @timeout) do
      {:ok, data} -> read_until_closed(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp response_cookie(headers) do
    cookies = for {"set-cookie", value} <- headers, do: hd(String.split(value, ";"))
    if cookies == [], do: nil, else: Enum.join(cookies, "; ")
  end
end
