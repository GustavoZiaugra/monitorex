defmodule Monitorex.InboundCollectionTest do
  @moduledoc """
  Sends requests to a real Phoenix endpoint, because the telemetry of a request
  that fails or that passes through several routers is hard to imitate.
  """
  use Monitorex.CollectorCase, async: false

  import ExUnit.CaptureLog

  alias Monitorex.Collector

  defmodule Controller do
    use Phoenix.Controller, formats: []

    def ok(conn, _params), do: text(conn, "ok")
    def boom(_conn, _params), do: raise("boom")
    def bad(_conn, _params), do: raise(Plug.BadRequestError)
    def missing_key(_conn, params), do: Map.fetch!(params, "missing")
    def throw_value(_conn, _params), do: throw(:value)
    def exit_reason(_conn, _params), do: exit(:reason)
  end

  defmodule PlainPlug do
    import Plug.Conn, only: [send_resp: 3]

    def init(opts), do: opts
    def call(conn, _opts), do: send_resp(conn, 200, "plain")
  end

  defmodule InnerRouter do
    use Phoenix.Router

    pipeline :broken do
      plug(:crash)
    end

    get("/in", Controller, :ok)
    get("/boom", Controller, :boom)

    scope "/" do
      pipe_through(:broken)
      get("/pipeline", Controller, :ok)
    end

    def crash(_conn, _opts), do: raise("pipeline")
  end

  # A plug around a router, as in `Plug.Builder`
  defmodule WrappedRouter do
    def init(opts), do: opts
    def call(conn, _opts), do: InnerRouter.call(conn, InnerRouter.init([]))
  end

  defmodule Router do
    use Phoenix.Router

    get("/ok", Controller, :ok)
    get("/boom", Controller, :boom)
    get("/bad", Controller, :bad)
    get("/missing-key", Controller, :missing_key)
    get("/throw", Controller, :throw_value)
    get("/exit", Controller, :exit_reason)
    forward("/fwd", InnerRouter)
    forward("/wrapped", WrappedRouter)
    forward("/plain", PlainPlug)
  end

  defmodule ErrorView do
    def render(template, _assigns), do: "error page #{template}"
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :monitorex
    plug(Router)
  end

  @moduletag monitorex: [sources: [:phoenix]]
  @moduletag capture_log: true

  setup do
    start_supervised!(
      {Endpoint,
       adapter: Bandit.PhoenixAdapter,
       server: true,
       http: [ip: {127, 0, 0, 1}, port: 0],
       secret_key_base: String.duplicate("i", 64),
       render_errors: [formats: [html: ErrorView], layout: false]}
    )

    {:ok, {_ip, port}} = Endpoint.server_info(:http)
    # All requests use one connection, so one process of the server handles them
    %{base: "http://127.0.0.1:#{port}"}
  end

  defp get(base, path, headers \\ []) do
    status = Req.get!(base <> path, retry: false, headers: headers).status
    # The server stores the event after it has sent the response
    Process.sleep(50)
    status
  end

  test "counts a request whose controller raises as an error", %{base: base} do
    assert get(base, "/boom", [{"authorization", "Basic " <> Base.encode64("alice:pw")}]) == 500

    assert route_counts() == %{"/boom" => {1, 1}}

    assert [event] = recent_inbound()
    assert %{status: 500, status_class: :server_error, method: "GET", consumer: "alice"} = event
    assert event.error == "RuntimeError"
    assert event.duration_ms > 0
    assert {"authorization", "••••redacted••••"} in event.request_headers
  end

  test "records the status that the exception stands for", %{base: base} do
    assert get(base, "/bad") == 400
    assert [%{status: 400, status_class: :client_error}] = recent_inbound()
  end

  # Such an exception holds the request, with its headers and parameters
  test "does not store what an exception says about the request", %{base: base} do
    headers = [{"cookie", "session=s3cret"}]
    assert get(base, "/missing-key?password=s3cret", headers) == 500
    assert get(base, "/fwd/no-such-route", headers) == 404

    events = recent_inbound()

    assert events |> Enum.map(& &1.error) |> Enum.sort() == [
             "KeyError",
             "Phoenix.Router.NoRouteError"
           ]

    refute inspect(events) =~ "s3cret"
  end

  test "counts a throw and an exit", %{base: base} do
    for path <- ["/throw", "/exit"] do
      # The server closes the connection after an exit
      _ = Req.get(base <> path, retry: false)
      Process.sleep(50)
    end

    assert route_counts() == %{"/throw" => {1, 1}, "/exit" => {1, 1}}
  end

  @tag monitorex: [sources: [:phoenix], inbound_path_prefixes: ["/api"]]
  test "applies :inbound_path_prefixes to requests that raise", %{base: base} do
    assert get(base, "/boom") == 500
    assert recent_inbound() == []
  end

  # `:consumer_fn` is code of the host application
  @tag monitorex: [sources: [:phoenix], consumer_fn: &__MODULE__.failing_consumer/1]
  test "keeps the monitoring when an event cannot be recorded", %{base: base} do
    :persistent_term.erase({Monitorex.Collector.Handlers, :last_failure})

    log =
      capture_log(fn ->
        for _ <- 1..2, do: assert(get(base, "/ok", [{"x-api-key", "s3cret"}]) == 200)
      end)

    assert length(String.split(log, "could not record a request: KeyError")) == 2
    refute log =~ "s3cret"
    refute log =~ "detached"

    Application.delete_env(:monitorex, :consumer_fn)
    assert get(base, "/ok") == 200
    assert route_counts() == %{"/ok" => {1, 0}}
  end

  def failing_consumer(conn), do: Map.fetch!(Map.new(conn.req_headers), "x-tenant")

  test "attaches missing handlers again", %{base: base} do
    :ok = :telemetry.detach({Collector, :phoenix_exception})
    send(Collector, :health_check)
    sync()

    assert get(base, "/boom") == 500
    assert route_counts() == %{"/boom" => {1, 1}}
  end

  test "counts a request through a forwarded router or plug once", %{base: base} do
    assert get(base, "/fwd/in") == 200
    assert get(base, "/wrapped/in") == 200
    assert get(base, "/plain/x") == 200

    assert route_counts() == %{
             "/fwd/in" => {1, 0},
             "/wrapped/in" => {1, 0},
             "/plain/x" => {1, 0}
           }
  end

  test "counts a failed request through a forwarded router once", %{base: base} do
    assert get(base, "/ok") == 200
    assert get(base, "/fwd/boom") == 500
    assert get(base, "/fwd/pipeline") == 500
    assert get(base, "/fwd/no-such-route") == 404

    assert route_counts() == %{
             "/ok" => {1, 0},
             "/fwd/boom" => {1, 1},
             "/fwd/pipeline" => {1, 1},
             "/fwd/no-such-route" => {1, 1}
           }
  end
end
