defmodule Monitorex.AlertsIntegrationTest do
  @moduledoc """
  Alerts from the recorded request to the notification, with the documented
  configuration, the running application and local HTTP and SMTP servers.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Config.Reader

  alias Monitorex.{AlertHistory, Alerts, Collector, Event, MissingDependency, Storage}
  alias Monitorex.Storage.SQLite
  alias Monitorex.{TestHttpServer, TestSmtpServer}

  @settings [
    :alerts,
    :alert_min_interval_seconds,
    :slack_webhook_url,
    :discord_webhook_url,
    :smtp
  ]

  setup do
    # Only the tests start a cleanup, so that no other evaluation uses up the debounce
    Application.stop(:monitorex)
    Application.put_env(:monitorex, :cleanup_interval_ms, :timer.hours(1))
    Application.put_env(:monitorex, :sources, [])
    {:ok, _} = Application.ensure_all_started(:monitorex)

    on_exit(fn ->
      Enum.each(
        [:cleanup_interval_ms, :sources | @settings],
        &Application.delete_env(:monitorex, &1)
      )

      Application.stop(:monitorex)
      Application.ensure_all_started(:monitorex)
    end)
  end

  defp record(host, attrs \\ []) do
    %Event{
      source: :finch,
      direction: :outbound,
      method: "GET",
      host: host,
      path: "/p",
      status: 200,
      status_class: :success,
      duration_ms: 10.0,
      timestamp: System.system_time(:microsecond)
    }
    |> struct!(attrs)
    |> Collector.handle_event()

    :sys.get_state(Collector)
  end

  defp record_error(host), do: record(host, status: 500, status_class: :server_error)

  defp put_rules(rules), do: Application.put_env(:monitorex, :alerts, rules)

  defp error_rule(attrs \\ []) do
    Map.merge(
      %{name: "Errors", metric: :error_rate, op: :gt, threshold: 0.05, window_seconds: 300},
      Map.new([notifiers: []] ++ attrs)
    )
  end

  defp names(alerts), do: alerts |> Enum.map(&to_string(&1.alert_name)) |> Enum.sort()

  # The configuration of the README, with local servers instead of the real services
  defp readme_config(http_url, smtp_options) do
    [_, section] = "README.md" |> File.read!() |> String.split("### Alerts & Notifications\n")
    [_, code] = Regex.run(~r/```elixir\n(.*?)```/s, section)

    config =
      ("import Config\n" <> code)
      |> String.replace("https://hooks.slack.com/services/...", http_url <> "/slack")
      |> String.replace("https://discord.com/api/webhooks/...", http_url <> "/discord")
      |> then(&Reader.eval!("README.md", &1))
      |> Keyword.fetch!(:monitorex)

    assert config[:slack_webhook_url] == http_url <> "/slack"
    assert config[:discord_webhook_url] == http_url <> "/discord"
    update_in(config[:smtp], &Keyword.merge(&1, smtp_options))
  end

  defp assert_readme_config_works do
    {server_options, cacerts} = TestSmtpServer.certificate()
    port = TestSmtpServer.start(tls: server_options, auth: true)

    url = TestHttpServer.start(200)

    url
    |> readme_config(relay: "localhost", port: port, tls_options: [cacerts: cacerts])
    |> Enum.each(fn {key, value} -> Application.put_env(:monitorex, key, value) end)

    for _ <- 1..20, do: record("h1", status: 500, status_class: :server_error, duration_ms: 5000)

    assert names(Alerts.evaluate()) == ["high_error_rate", "high_latency"]

    paths =
      for _ <- 1..4 do
        assert_receive {:http_request, "POST " <> rest}, 5_000
        rest |> String.split(" ") |> hd()
      end

    assert Enum.sort(paths) == ["/discord", "/discord", "/slack", "/slack"]

    for _ <- 1..2 do
      assert_receive {:smtp_session, %{tls: true} = session}, 5_000
      assert "MAIL FROM:<monitorex@example.com>" in session.commands
      assert "RCPT TO:<oncall@example.com>" in session.commands
      assert session.data =~ "Subject: [Monitorex] high_"
    end
  end

  describe "the configuration of the README" do
    test "fires and notifies Slack, Discord and email" do
      assert_readme_config_works()
    end

    test "works without hackney" do
      MissingDependency.hide(:hackney)
      refute Code.ensure_loaded?(:hackney)
      assert_readme_config_works()
    end
  end

  test "alerts fire with the SQLite backend" do
    path = Path.join(System.tmp_dir!(), "monitorex_#{System.unique_integer([:positive])}.db")
    Application.put_env(:monitorex, :sqlite_path, path)
    Application.put_env(:monitorex, :storage_backend, SQLite)

    on_exit(fn ->
      Enum.each([:sqlite_path, :storage_backend], &Application.delete_env(:monitorex, &1))
      File.rm(path)
    end)

    put_rules([error_rule()])
    record_error("h1")
    assert [%{host: "h1", value: 1.0}] = Alerts.evaluate()
  end

  test "a rule with an empty :notifiers list does not use the global notifiers" do
    Application.put_env(:monitorex, :slack_webhook_url, TestHttpServer.start(200))
    put_rules([error_rule(notifiers: [])])
    record_error("h1")

    assert [_] = Alerts.evaluate()
    refute_receive {:http_request, _}, 200
  end

  for hackney? <- [true, false] do
    test "notifiers of a rule are called, hackney installed: #{hackney?}" do
      unless unquote(hackney?), do: MissingDependency.hide(:hackney)
      url = TestHttpServer.start(200)
      smtp_port = TestSmtpServer.start()
      Application.put_env(:monitorex, :smtp, relay: "127.0.0.1", port: smtp_port)

      put_rules([
        error_rule(
          notifiers: [
            webhook: url <> "/hook",
            slack: url <> "/slack",
            discord: url <> "/discord",
            email: "ops@example.com"
          ]
        )
      ])

      record_error("h1")
      assert [_] = Alerts.evaluate()

      bodies =
        for _ <- 1..3, into: %{} do
          assert_receive {:http_request, "POST " <> rest}, 5_000
          [head, body] = String.split(rest, "\r\n\r\n", parts: 2)
          assert String.downcase(head) =~ "content-type: application/json"
          {rest |> String.split(" ") |> hd(), Jason.decode!(body)}
        end

      assert %{"alert_name" => "Errors", "host" => "h1", "value" => 1.0} = bodies["/hook"]
      refute Map.has_key?(bodies["/hook"], "notifiers")
      assert bodies["/slack"]["text"] =~ "Errors"
      assert [%{"title" => title}] = bodies["/discord"]["embeds"]
      assert title =~ "Errors"

      assert_receive {:smtp_session, session}, 5_000
      assert "RCPT TO:<ops@example.com>" in session.commands
      assert session.data =~ "Errors"
    end
  end

  describe ":host_down" do
    test "does not fire for a host that was just seen" do
      put_rules([
        %{name: "down", metric: :host_down, op: :gt, threshold: 60, window_seconds: 60}
      ])

      record("h1")
      assert Alerts.evaluate() == []
    end

    test "fires when the window has passed, with only the documented keys" do
      put_rules([%{name: "down", metric: :host_down, window_seconds: 1, notifiers: []}])
      record("h1")
      Process.sleep(2_100)

      assert [%{host: "h1", metric: :host_down, threshold: 1, operator: :gt}] = Alerts.evaluate()
    end
  end

  test "a rule that is not valid does not stop the Collector or the other rules" do
    put_rules([
      %{metric: :host_down, window_seconds: 60, notifiers: []},
      %{name: "no threshold", metric: :error_rate, op: :gt},
      %{name: "op", metric: :error_rate, op: :above, threshold: 0.1},
      %{name: "metric", metric: :typo, threshold: 0.1},
      %{name: "window", metric: :error_rate, threshold: 0.1, window_seconds: "60"},
      %{name: "notifiers", metric: :error_rate, threshold: 0.1, notifiers: "x"},
      :not_a_map,
      error_rule(name: "valid")
    ])

    record_error("h1")
    pid = Process.whereis(Collector)

    log =
      capture_log(fn ->
        for _ <- 1..2 do
          send(Collector, :cleanup)
          :sys.get_state(Collector)
        end
      end)

    assert Process.whereis(Collector) == pid
    assert [%{host: "h1"}] = Storage.list_hosts()
    assert ["valid"] = names(AlertHistory.list_history())

    # Each problem is reported once, not at every cleanup
    for name <- ["no threshold", "op", "metric", "window", "notifiers"] do
      assert [_, _] = String.split(log, ~s("#{name}")), "expected one warning for #{name}"
    end
  end

  test "a mistake in the notifier settings does not stop the Collector" do
    put_rules([Map.delete(error_rule(), :notifiers)])
    # Not the documented keyword list
    Application.put_env(:monitorex, :smtp, "smtp.example.com")
    record_error("h1")
    pid = Process.whereis(Collector)

    log =
      capture_log(fn ->
        send(Collector, :cleanup)
        Process.sleep(200)
      end)

    assert Process.whereis(Collector) == pid
    assert [%{host: "h1"}] = Storage.list_hosts()
    assert log =~ "alert evaluation failed"
  end

  test "add_rule/1 and remove_rule/1 decide which rules are evaluated" do
    put_rules([error_rule(name: "configured")])
    Application.put_env(:monitorex, :alert_min_interval_seconds, 0)
    record_error("h1")

    :ok = Alerts.add_rule(error_rule(name: "runtime"))
    assert names(Alerts.evaluate()) == ["configured", "runtime"]

    :ok = Alerts.remove_rule("configured")
    assert names(Alerts.evaluate()) == ["runtime"]
    assert [%{name: "runtime"}] = Alerts.list_rules()

    :ok = Alerts.remove_rule("runtime")
    assert Alerts.evaluate() == []
    assert Alerts.remove_rule("configured") == :not_found

    :ok = Alerts.add_rule(error_rule(name: "configured"))
    assert names(Alerts.evaluate()) == ["configured"]
  end

  test "requests_per_min is a rate, not the number of requests since the start" do
    rule = %{name: "rpm", metric: :requests_per_min, op: :gt, window_seconds: 300, notifiers: []}
    for _ <- 1..100, do: record("h1")

    # 100 requests in a window of 5 minutes are about 20 per minute
    put_rules([Map.put(rule, :threshold, 50)])
    assert Alerts.evaluate() == []

    put_rules([Map.put(rule, :threshold, 15)])
    assert [%{value: value}] = Alerts.evaluate()
    assert_in_delta value, 20, 0.5
  end

  test "a rule fires again after its own min_interval_seconds" do
    put_rules([error_rule(name: "short", min_interval_seconds: 1), error_rule(name: "default")])
    record_error("h1")

    assert names(Alerts.evaluate()) == ["default", "short"]
    assert Alerts.evaluate() == []
    Process.sleep(2_100)
    assert names(Alerts.evaluate()) == ["short"]
  end

  test "a snoozed alert does not fire until the snooze ends" do
    url = TestHttpServer.start(200)
    Application.put_env(:monitorex, :alert_min_interval_seconds, 0)
    put_rules([error_rule(notifiers: [webhook: url])])
    record_error("h1")

    assert [alert] = Alerts.evaluate()
    assert_receive {:http_request, _}, 5_000

    :ok = AlertHistory.snooze(alert.id, 2)
    record_error("h2")
    assert [%{host: "h2"}] = Alerts.evaluate()
    assert_receive {:http_request, _}, 5_000
    refute_receive {:http_request, _}, 200

    Process.sleep(2_100)
    assert ["h1", "h2"] = Alerts.evaluate() |> Enum.map(& &1.host) |> Enum.sort()
  end

  test "keeps every alert that fires at the same time" do
    put_rules([error_rule()])
    for i <- 1..500, do: record_error("h#{i}")

    alerts = Alerts.evaluate()
    history = AlertHistory.list_history(limit: 10_000)

    assert length(alerts) == 500
    assert length(history) == 500
    assert MapSet.new(alerts, &{&1.id, &1.host}) == MapSet.new(history, &{&1.id, &1.host})
  end
end
