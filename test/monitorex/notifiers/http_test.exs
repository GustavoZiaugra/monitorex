defmodule Monitorex.Notifiers.HTTPTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Monitorex.{MissingDependency, TestHttpServer, TestSmtpServer}
  alias Monitorex.Notifiers.{HTTP, Slack}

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

  defp https_server(server_options) do
    options = server_options ++ [active: false, mode: :binary, ip: {127, 0, 0, 1}]
    {:ok, listener} = :ssl.listen(0, options)
    {:ok, {_address, port}} = :ssl.sockname(listener)
    owner = self()

    {:ok, _pid} =
      Task.start_link(fn ->
        {:ok, socket} = :ssl.transport_accept(listener)

        with {:ok, socket} <- :ssl.handshake(socket, 5_000),
             {:ok, request} <- :ssl.recv(socket, 0, 5_000) do
          send(owner, {:https_request, request})
          :ssl.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")
        else
          {:error, reason} -> send(owner, {:refused, reason})
        end
      end)

    port
  end

  for hackney? <- [true, false] do
    describe "hackney installed: #{hackney?}" do
      setup do
        {:ok, _} = Application.ensure_all_started([:inets, :ssl])
        unless unquote(hackney?), do: MissingDependency.hide(:hackney)
        assert Code.ensure_loaded?(:hackney) == unquote(hackney?)
        :ok
      end

      test "posts JSON and returns :ok" do
        assert Slack.notify(@alert, TestHttpServer.start(200) <> "/services/T/B?x=1") == :ok
        assert_receive {:http_request, "POST /services/T/B?x=1 HTTP/1.1" <> request}
        [headers, body] = String.split(request, "\r\n\r\n", parts: 2)
        assert String.downcase(headers) =~ "content-type: application/json"
        assert %{"text" => "🚨 Monitorex Alert: High error rate"} = Jason.decode!(body)
      end

      test "returns errors without logging the URL, which is a secret" do
        url = TestHttpServer.start(404, "no_service")

        log =
          capture_log(fn ->
            assert HTTP.post_json(url <> "/T0/s3cret", %{}, "Slack") ==
                     {:error, {:http_error, 404}}

            assert {:error, _} = HTTP.post_json("http://127.0.0.1:1/s3cret", %{}, "Slack")
          end)

        assert log =~ "Slack notifier returned 404"
        assert log =~ "no_service"
        assert log =~ "Slack notifier failed"
        refute log =~ "s3cret"
      end

      test "does not send to a server whose certificate is not trusted" do
        {server_options, _cacerts} = TestSmtpServer.certificate()
        port = https_server(server_options)

        capture_log(fn ->
          assert {:error, _} = HTTP.post_json("https://localhost:#{port}/hook", %{}, "Slack")
        end)

        assert_receive {:refused, _}, 5_000
      end
    end
  end

  test "without hackney, uses the trusted certificates of the system for https" do
    {server_options, cacerts} = TestSmtpServer.certificate()
    MissingDependency.hide(:hackney)

    path = Path.join(System.tmp_dir!(), "monitorex_ca_#{System.unique_integer([:positive])}.pem")
    entries = for der <- cacerts, do: {:Certificate, der, :not_encrypted}
    File.write!(path, :public_key.pem_encode(entries))
    :ok = :public_key.cacerts_load(path)

    on_exit(fn ->
      :public_key.cacerts_clear()
      File.rm(path)
    end)

    port = https_server(server_options)
    assert HTTP.post_json("https://localhost:#{port}/hook", %{a: 1}, "Slack") == :ok
    assert_receive {:https_request, "POST /hook" <> _}
  end
end
