defmodule Monitorex.BrowserTest do
  @moduledoc """
  Uses the dashboard as a browser, or a hostile client, does: over HTTP and the
  LiveView WebSocket of a host application. See `Monitorex.BrowserApp`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Monitorex.BrowserClient

  alias Monitorex.AlertHistory
  alias Monitorex.Alerts
  alias Monitorex.BrowserApp
  alias Monitorex.BrowserApp.Endpoint
  alias Monitorex.Collector
  alias Monitorex.Event
  alias Monitorex.Storage
  alias Monitorex.Storage.SQLite
  alias Plug.Conn

  @moduletag :capture_log

  @routers [BrowserApp.DocumentedRouter, BrowserApp.BrowserRouter]

  # The example from the README
  defmodule ReadmeResolver do
    @behaviour Monitorex.Resolver

    @impl true
    def resolve_user(conn) do
      case Conn.get_session(conn, :current_user) do
        nil -> %{id: nil, name: "guest"}
        user -> %{id: user.id, name: user.name}
      end
    end

    @impl true
    def resolve_access(%{id: nil}) do
      {:forbidden, "/login"}
    end

    def resolve_access(_user) do
      :all
    end
  end

  # Returns what the host application stores, and one access level per user
  defmodule LevelResolver do
    @behaviour Monitorex.Resolver

    @impl true
    def resolve_user(conn), do: Conn.get_session(conn, :current_user)

    @impl true
    def resolve_access(%{name: "reader"}), do: :read_only
    def resolve_access(%{name: "admin"}), do: :all
    def resolve_access(_user), do: {:forbidden, "/login"}
  end

  # These do not look at the request
  defmodule DenyAllResolver do
    @behaviour Monitorex.Resolver
    @impl true
    def resolve_user(_conn), do: %{id: nil}
    @impl true
    def resolve_access(_user), do: {:forbidden, "/login"}
  end

  defmodule ReadOnlyResolver do
    @behaviour Monitorex.Resolver
    @impl true
    def resolve_user(_conn), do: %{id: 1}
    @impl true
    def resolve_access(_user), do: :read_only
  end

  setup do
    # Only requests to the host application are recorded, not the ones that a
    # test makes to look at the result
    configure(:inbound_path_prefixes, ["/any", "/monitoring/api/x"])
    configure(:sources, [:phoenix])
    configure(:cleanup_interval_ms, 60_000)
    configure(:browser_app_router, hd(@routers))
    start_supervised!({BrowserApp.Endpoint, BrowserApp.endpoint_options()})
    {:ok, {_address, port}} = Endpoint.server_info(:http)
    %{port: port}
  end

  setup :restart_monitorex

  defp configure(key, value) do
    previous = Application.fetch_env(:monitorex, key)
    Application.put_env(:monitorex, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:monitorex, key, value)
        :error -> Application.delete_env(:monitorex, key)
      end
    end)
  end

  # Gives the test empty tables and a Collector that has read the configuration
  defp restart_monitorex(context) do
    if context[:sqlite] do
      path = Path.join(System.tmp_dir!(), "monitorex_#{System.unique_integer([:positive])}.db")
      configure(:storage_backend, SQLite)
      configure(:sqlite_path, path)
      on_exit(fn -> File.rm(path) end)
    end

    restart = fn ->
      capture_log(fn ->
        Application.stop(:monitorex)
        for name <- [Collector, Alerts, AlertHistory], do: stop_stray(name)
        {:ok, _} = Application.ensure_all_started(:monitorex)
      end)
    end

    restart.()
    on_exit(restart)
  end

  defp stop_stray(name) do
    if pid = Process.whereis(name), do: GenServer.stop(pid)
  end

  defp record_outbound do
    Collector.handle_event(%Event{
      source: :finch,
      direction: :outbound,
      method: "GET",
      host: "internal.example.com",
      path: "/secret-path",
      full_url: "https://internal.example.com/secret-path",
      status: 200,
      status_class: :success,
      duration_ms: 1.0,
      timestamp: System.system_time(:microsecond)
    })

    :sys.get_state(Collector)
  end

  defp login(port, name), do: get(port, "/login/#{name}").cookie

  defp location(response), do: List.keyfind(response.headers, "location", 0)

  describe "probes through the documented pipeline" do
    test "get JSON from the health check and text from the metrics", %{port: port} do
      record_outbound()

      for accept <- ["application/json", "*/*"] do
        response =
          request(port, "GET", "/monitoring/monitorex/health", headers: [{"accept", accept}])

        assert response.status == 200
        assert %{"status" => "healthy"} = Jason.decode!(response.body)
      end

      metrics = get(port, "/monitoring/monitorex/metrics")
      assert metrics.status == 200
      assert metrics.body =~ ~s(monitorex_requests_total{host="internal.example.com")
    end

    test "the pages stay HTML", %{port: port} do
      page = request(port, "GET", "/monitoring", headers: [{"accept", "application/json"}])
      assert page.status == 200
      assert {_, "text/html" <> _} = List.keyfind(page.headers, "content-type", 0)
      assert page.body =~ "<!DOCTYPE html>"
    end
  end

  for router <- @routers do
    describe "a browser on #{inspect(router)}" do
      setup do
        Application.put_env(:monitorex, :browser_app_router, unquote(router))
      end

      test "gets the script and connects the LiveView", %{port: port} do
        page = get(port, "/monitoring/timeline")
        assert page.status == 200
        [_, script] = Regex.run(~r/<script defer src="([^"]+)"/, page.body)

        assert %{status: 200, body: "" <> body} = get(port, script, page.cookie)
        assert byte_size(body) > 0
        assert {:ok, _view} = join(port, "/monitoring/timeline")
      end

      test "connects when the application already stored a CSRF token", %{port: port} do
        %{cookie: cookie} = get(port, "/form")
        assert {:ok, _view} = join(port, "/monitoring", cookie: cookie)
      end

      test "is refused without the CSRF token of the session", %{port: port} do
        other = get(port, "/form")

        assert {:error, %{"reason" => "stale"}} =
                 join(port, "/monitoring", csrf_token: other.body)

        assert {:error, %{"reason" => "stale"}} = join(port, "/monitoring", csrf_token: "")

        assert {:error, %{"reason" => "stale"}} =
                 join(port, "/monitoring", socket_cookie: other.cookie)

        assert {:error, %{"reason" => "stale"}} = join(port, "/monitoring", socket_cookie: nil)
      end

      test "keeps the protection of the application's own routes", %{port: port} do
        # Visiting the dashboard must not change what the session accepts
        form = get(port, "/form")
        page = get(port, "/monitoring", form.cookie)

        body = URI.encode_query(_csrf_token: form.body)
        type = {"content-type", "application/x-www-form-urlencoded"}

        send_form =
          &request(port, "POST", "/form", cookie: page.cookie, body: &1, headers: [type])

        assert send_form.(body).status == 200

        capture_log(fn ->
          assert send_form.("_csrf_token=wrong").status == 403
          assert get(port, "/host.js", page.cookie).status == 403
        end)
      end
    end

    describe "a resolver on #{inspect(router)}" do
      setup do
        Application.put_env(:monitorex, :browser_app_router, unquote(router))
        record_outbound()
        :ok
      end

      test "from the README protects pages and exports", %{port: port} do
        configure(:resolver, ReadmeResolver)

        for path <- ~w(/monitoring /monitoring/timeline /monitoring/export/outbound_recent/json
                       /monitoring/export/outbound_overview/csv /monitoring/export/x/xml) do
          response = get(port, path)

          assert {path, 302, {"location", "/login"}} ==
                   {path, response.status, location(response)}

          refute response.body =~ "internal.example.com"
        end

        cookie = login(port, "Ada")
        assert {:ok, _view} = join(port, "/monitoring/outbound_recent", cookie: cookie)

        for path <- ~w(/monitoring/export/outbound_recent/json
                       /monitoring/export/outbound_overview/csv) do
          response = get(port, path, cookie)
          assert response.status == 200
          assert response.body =~ "internal.example.com"
        end
      end

      test "that forbids access also protects the exports", %{port: port} do
        configure(:resolver, DenyAllResolver)

        for page <- ~w(outbound_recent outbound_overview timeline inbound_consumers),
            format <- ~w(json csv) do
          response = get(port, "/monitoring/export/#{page}/#{format}")
          assert {response.status, location(response)} == {302, {"location", "/login"}}
          refute response.body =~ "internal.example.com"
        end
      end

      test "lets :read_only users export", %{port: port} do
        configure(:resolver, LevelResolver)

        assert get(port, "/monitoring/export/outbound_recent/json", login(port, "reader")).status ==
                 200
      end

      test "does not put the user in the page", %{port: port} do
        configure(:resolver, LevelResolver)
        page = get(port, "/monitoring", login(port, "admin"))
        [_, session] = Regex.run(~r/data-phx-session="([^"]+)"/, page.body)

        decoded =
          session
          |> String.split(".")
          |> Enum.map_join(fn part ->
            case Base.url_decode64(part, padding: false) do
              {:ok, binary} -> binary
              :error -> ""
            end
          end)

        assert decoded =~ "mount_prefix"
        refute decoded =~ "hash-of-admin"
      end
    end
  end

  describe "a :read_only user" do
    setup do
      configure(:browser_app_router, BrowserApp.BrowserRouter)
      id = System.unique_integer([:positive])

      AlertHistory.record_alert(%{
        id: id,
        alert_name: "High error rate",
        host: "api.example.com",
        value: 0.15,
        threshold: 0.05,
        operator: :gt,
        reason: "error rate too high",
        timestamp: System.system_time(:second),
        metric: :error_rate,
        status: :firing,
        acknowledged_at: nil,
        snoozed_until: nil
      })

      %{alert_id: id}
    end

    defp status(id) do
      Enum.find_value(AlertHistory.list_history(limit: 100), &if(&1.id == id, do: &1.status))
    end

    test "cannot change alerts, even with events the page does not offer",
         %{port: port, alert_id: id} do
      configure(:resolver, ReadOnlyResolver)

      for query <- ["", "?read_only=false", "?read_only="] do
        assert {:ok, view} = join(port, "/monitoring/alerts" <> query)
        assert view.html =~ "High error rate"
        refute view.html =~ "Acknowledge"
        refute view.html =~ "Snooze"

        refute inspect(view.rendered, limit: :infinity, printable_limit: :infinity) =~
                 "Acknowledge"

        click(view, "acknowledge", %{id: "#{id}"})
        assert status(id) == :firing
        click(view, "snooze", %{id: "#{id}", minutes: "15"})
        assert status(id) == :firing
      end
    end

    test "is decided per user, not by the URL", %{port: port, alert_id: id} do
      configure(:resolver, LevelResolver)
      reader = login(port, "reader")
      refute get(port, "/monitoring/alerts", reader).body =~ "Acknowledge"

      admin = login(port, "admin")
      assert {:ok, view} = join(port, "/monitoring/alerts?read_only=true", cookie: admin)
      assert view.html =~ "Acknowledge"
      click(view, "acknowledge", %{id: "#{id}"})
      assert status(id) == :acknowledged
    end
  end

  for backend <- [:ets, :sqlite] do
    describe "hostile requests with the #{backend} backend" do
      @describetag [{backend, true}]

      test "do not break the pages, the API or the exports", %{port: port} do
        bad = <<255, 254>>
        unknown_method = "ZQ" <> Base.encode32(:crypto.strong_rand_bytes(8), padding: false)
        basic = {"authorization", "Basic " <> Base.encode64(bad <> ":x")}

        requests = [
          {"PATCH", "/any/patch", []},
          {unknown_method, "/monitoring/api/x", []},
          {unknown_method, "/any/unknown", []},
          {"X" <> bad, "/any/method", []},
          {"GET", "/any/path" <> bad, []},
          {"GET", "/any/basic", [basic]},
          {"GET", "/any/key", [{"x-api-key", bad <> "123"}]},
          {"GET", "/any/header", [{"x-other", bad}]}
        ]

        for {method, path, headers} <- requests do
          request(port, method, path, headers: headers)
        end

        # An event is recorded after the response is sent
        last = "/any/header"
        assert wait_until(fn -> Enum.any?(Storage.list_routes(), &(&1.path == last)) end)

        for path <- ~w(consumers routes events?direction=inbound) do
          response = get(port, "/monitoring/api/" <> path)
          assert {path, 200} == {path, response.status}
          assert %{"ok" => true, "data" => [_ | _]} = Jason.decode!(response.body)
        end

        for page <- ~w(inbound_consumers inbound_overview inbound_recent),
            format <- ~w(json csv) do
          response = get(port, "/monitoring/export/#{page}/#{format}")
          assert {page, format, 200} == {page, format, response.status}
          assert String.valid?(response.body)
        end

        for page <- ~w(inbound inbound_consumers inbound_recent timeline?direction=inbound) do
          assert {:ok, _view} = join(port, "/monitoring/" <> page)
        end

        for %{timestamp: timestamp} <- Storage.list_recent_inbound() do
          page = "/monitoring/timeline?direction=inbound&selected=#{timestamp}"
          assert {:ok, _view} = join(port, page)
        end

        methods = Enum.map(Storage.list_recent_inbound(), & &1.method)
        assert "PATCH" in methods
        assert unknown_method in methods
        assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_method) end
      end
    end
  end

  test "a link with invalid UTF-8 opens its page", %{port: port} do
    for path <- ~w(/monitoring/host/%FF /monitoring/route/GET%3A%2F%FF%FE /monitoring/%FF) do
      assert {^path, {:ok, _view}} = {path, join(port, path)}
    end
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
