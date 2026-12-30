defmodule Monitorex.TestHttpServer do
  @moduledoc """
  Minimal HTTP/1.1 server on 127.0.0.1 for tests that run a real HTTP client.

  Each connection serves one request, sends `{:http_request, raw}` to the
  process that started the server, and answers with the configured status.
  """

  @doc "Starts a server linked to the caller and returns its base URL."
  def start(status, body \\ "ok") do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    owner = self()

    response =
      "HTTP/1.1 #{status} Status\r\ncontent-length: #{byte_size(body)}\r\n" <>
        "content-type: text/plain\r\nconnection: close\r\n\r\n" <> body

    {:ok, _pid} = Task.start_link(fn -> accept_loop(listener, owner, response) end)
    "http://127.0.0.1:#{port}"
  end

  defp accept_loop(listener, owner, response) do
    {:ok, socket} = :gen_tcp.accept(listener)
    send(owner, {:http_request, read_request(socket, "")})
    :ok = :gen_tcp.send(socket, response)
    :ok = :gen_tcp.close(socket)
    accept_loop(listener, owner, response)
  end

  defp read_request(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> data
    if complete?(acc), do: acc, else: read_request(socket, acc)
  end

  defp complete?(request) do
    with [headers, body] <- String.split(request, "\r\n\r\n", parts: 2) do
      case Regex.run(~r/content-length: (\d+)/i, headers) do
        [_, length] -> byte_size(body) >= String.to_integer(length)
        nil -> true
      end
    else
      _ -> false
    end
  end
end
