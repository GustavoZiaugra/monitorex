defmodule Monitorex.TestSmtpServer do
  @moduledoc """
  Minimal SMTP server on 127.0.0.1 for tests that run the real `gen_smtp` client.

  When a session ends, the process that started the server receives
  `{:smtp_session, session}`, where `session` has the `:commands` of the client,
  the `:data` of the message (`nil` if none was sent) and whether the session
  used `:tls`.
  """

  @doc """
  Starts a server linked to the caller and returns its port.

  ## Options

    * `:tls` — server options for `:ssl.handshake/2`. The server then offers STARTTLS.
    * `:auth` — offers `AUTH PLAIN` (default: `false`)
    * `:reject_recipients` — answers 550 to `RCPT TO` (default: `false`)
  """
  def start(opts \\ []) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    owner = self()
    {:ok, _pid} = Task.start_link(fn -> accept_loop(listener, owner, opts) end)
    port
  end

  @doc """
  Creates a certificate for `localhost`. Returns `{server_options, ca_certificates}`.
  """
  def certificate do
    alt_name = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: key ++ [extensions: [alt_name]]},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    {Keyword.take(server, [:cert, :key]), client[:cacerts]}
  end

  defp accept_loop(listener, owner, opts) do
    {:ok, socket} = :gen_tcp.accept(listener)

    state = %{
      transport: :gen_tcp,
      socket: socket,
      opts: opts,
      session: %{commands: [], data: nil, tls: false}
    }

    reply(state, "220 test ESMTP")
    session = serve(state)

    send(owner, {:smtp_session, %{session | commands: Enum.reverse(session.commands)}})
    accept_loop(listener, owner, opts)
  end

  defp serve(state) do
    case state.transport.recv(state.socket, 0, 5_000) do
      {:ok, line} ->
        line = String.trim_trailing(line)
        state = update_in(state.session.commands, &[line | &1])
        line |> String.split(" ") |> hd() |> String.upcase() |> command(state)

      {:error, _reason} ->
        state.session
    end
  end

  defp command("EHLO", state) do
    extensions =
      ["test"] ++
        if(state.opts[:tls] && !state.session.tls, do: ["STARTTLS"], else: []) ++
        if(state.opts[:auth], do: ["AUTH PLAIN"], else: [])

    {last, first} = List.pop_at(extensions, -1)
    Enum.each(first, &reply(state, "250-#{&1}"))
    reply(state, "250 #{last}")
    serve(state)
  end

  defp command("STARTTLS", state) do
    reply(state, "220 ready")

    case :ssl.handshake(state.socket, state.opts[:tls], 5_000) do
      {:ok, socket} ->
        serve(%{state | transport: :ssl, socket: socket, session: %{state.session | tls: true}})

      {:error, _reason} ->
        state.session
    end
  end

  defp command("AUTH", state), do: reply_and_serve(state, "235 accepted")

  defp command("RCPT", state) do
    answer = if state.opts[:reject_recipients], do: "550 no such user", else: "250 ok"
    reply_and_serve(state, answer)
  end

  defp command("DATA", state) do
    reply(state, "354 go on")
    data = read_data(state, "")
    reply(state, "250 queued")
    serve(put_in(state.session.data, data))
  end

  defp command("QUIT", state) do
    reply(state, "221 bye")
    state.transport.close(state.socket)
    state.session
  end

  defp command(_other, state), do: reply_and_serve(state, "250 ok")

  defp read_data(state, acc) do
    case state.transport.recv(state.socket, 0, 5_000) do
      {:ok, ".\r\n"} -> acc
      {:ok, line} -> read_data(state, acc <> line)
    end
  end

  defp reply_and_serve(state, line) do
    reply(state, line)
    serve(state)
  end

  defp reply(state, line), do: state.transport.send(state.socket, line <> "\r\n")
end
