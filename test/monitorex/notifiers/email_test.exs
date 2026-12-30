defmodule Monitorex.Notifiers.EmailTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Monitorex.MissingDependency
  alias Monitorex.Notifiers.Email
  alias Monitorex.TestSmtpServer

  @alert %{
    alert_name: "High error rate",
    host: "api.example.com",
    metric: :error_rate,
    value: 0.25,
    threshold: 0.05,
    operator: :gt,
    reason: "error rate too high",
    timestamp: 1_700_000_000
  }

  setup do
    on_exit(fn -> :meck.unload() end)
    :ok
  end

  test "returns :ok on successful send" do
    :meck.new(:gen_smtp_client, [:unstick])
    :meck.expect(:gen_smtp_client, :send_blocking, fn _email, _opts -> "queued\r\n" end)

    assert Email.notify(@alert, %{to: "oncall@example.com"}) == :ok
  end

  test "supports string recipient" do
    :meck.new(:gen_smtp_client, [:unstick])
    :meck.expect(:gen_smtp_client, :send_blocking, fn _email, _opts -> "queued\r\n" end)

    assert Email.notify(@alert, "oncall@example.com") == :ok
  end

  test "returns smtp_permanent_failure on permanent failure" do
    :meck.new(:gen_smtp_client, [:unstick])

    :meck.expect(:gen_smtp_client, :send_blocking, fn _email, _opts ->
      {:error, :no_more_hosts, {:permanent_failure, ~c"mx", "bad"}}
    end)

    assert Email.notify(@alert, %{to: "oncall@example.com"}) == {:error, :smtp_permanent_failure}
  end

  test "returns error on other smtp failure" do
    :meck.new(:gen_smtp_client, [:unstick])
    :meck.expect(:gen_smtp_client, :send_blocking, fn _email, _opts -> {:error, :no_relay} end)

    assert Email.notify(@alert, %{to: "oncall@example.com"}) == {:error, :no_relay}
  end

  describe "with a real SMTP session" do
    setup do
      on_exit(fn ->
        Enum.each([:smtp, :smtp_relay, :smtp_port], &Application.delete_env(:monitorex, &1))
      end)
    end

    defp session do
      assert_receive {:smtp_session, session}, 5_000
      session
    end

    test "delivers a message with the documented settings" do
      {server_options, cacerts} = TestSmtpServer.certificate()

      Application.put_env(:monitorex, :smtp,
        relay: "localhost",
        port: TestSmtpServer.start(tls: server_options, auth: true),
        username: "alerts@example.com",
        password: "secret",
        from: "Monitorex <monitorex@example.com>",
        to: ["oncall@example.com", "ops@example.com"],
        tls_options: [cacerts: cacerts]
      )

      assert Email.notify(@alert, %{}) == :ok
      session = session()

      auth = "AUTH PLAIN " <> Base.encode64("\0alerts@example.com\0secret")
      assert auth in session.commands
      assert "MAIL FROM:<monitorex@example.com>" in session.commands
      assert "RCPT TO:<oncall@example.com>" in session.commands
      assert "RCPT TO:<ops@example.com>" in session.commands

      [headers, body] = String.split(session.data, "\r\n\r\n", parts: 2)
      assert headers =~ "Subject: [Monitorex] High error rate on api.example.com"
      assert headers =~ "To: oncall@example.com, ops@example.com"
      assert body =~ "Reason:    error rate too high\r\n"
      refute String.replace(session.data, "\r\n", "") =~ "\n"
    end

    test "does not send the password to a server with a certificate that is not trusted" do
      {server_options, _cacerts} = TestSmtpServer.certificate()

      Application.put_env(:monitorex, :smtp,
        relay: "localhost",
        port: TestSmtpServer.start(tls: server_options, auth: true),
        username: "alerts@example.com",
        password: "secret"
      )

      capture_log(fn -> assert {:error, _} = Email.notify(@alert, "oncall@example.com") end)
      refute Enum.any?(session().commands, &(&1 =~ "AUTH"))
    end

    test "uses the older settings and a relay without a login" do
      {server_options, _cacerts} = TestSmtpServer.certificate()
      Application.put_env(:monitorex, :smtp_relay, "127.0.0.1")
      Application.put_env(:monitorex, :smtp_port, TestSmtpServer.start(tls: server_options))

      assert Email.notify(@alert, "oncall@example.com") == :ok
      assert "MAIL FROM:<monitorex@localhost>" in session().commands
    end

    test "keeps line breaks and other characters of a name out of the headers" do
      Application.put_env(:monitorex, :smtp, relay: "127.0.0.1", port: TestSmtpServer.start())
      alert = %{@alert | alert_name: "Erro é\r\nBcc: x@example.com", reason: "não"}

      assert Email.notify(alert, "oncall@example.com") == :ok
      data = session().data
      [header, _] = String.split(data, "\r\n\r\n", parts: 2)
      refute header =~ ~r/^Bcc:/m
      assert {"text", "plain", headers, _, body} = :mimemail.decode(data, encoding: :none)
      assert {_, "=?UTF-8?Q?" <> _} = List.keyfind(headers, "Subject", 0)
      assert body =~ "Reason:    não"
    end

    test "returns an error when the server rejects the message" do
      port = TestSmtpServer.start(reject_recipients: true)
      Application.put_env(:monitorex, :smtp, relay: "127.0.0.1", port: port)

      assert capture_log(fn ->
               assert Email.notify(@alert, "nobody@example.com") ==
                        {:error, :smtp_permanent_failure}
             end) =~ "nobody@example.com"
    end

    test "returns an error when there is no server or no recipient" do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      :gen_tcp.close(listener)
      Application.put_env(:monitorex, :smtp, relay: "127.0.0.1", port: port)

      capture_log(fn ->
        assert {:error, {:network_failure, _, _}} = Email.notify(@alert, "oncall@example.com")
        assert Email.notify(@alert, %{}) == {:error, :no_recipient}
      end)
    end
  end

  test "says that gen_smtp is missing" do
    MissingDependency.hide(:gen_smtp)

    assert capture_log(fn ->
             assert Email.notify(@alert, "oncall@example.com") ==
                      {:error, :gen_smtp_not_installed}
           end) =~ ":gen_smtp"
  end
end
