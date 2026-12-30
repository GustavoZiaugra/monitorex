defmodule Monitorex.BrowserApp do
  @moduledoc """
  A small host application that mounts the dashboard behind a real HTTP server,
  with a session, a login and each pipeline that the documentation describes.

  Phoenix's test helpers skip the socket transport and its CSRF check, so they
  cannot show whether a browser would connect. Use `Monitorex.BrowserClient` to
  talk to this application.
  """

  defmodule HostController do
    @moduledoc false
    use Phoenix.Controller, formats: []

    alias Plug.CSRFProtection

    def init(action), do: action

    def call(conn, action), do: apply(__MODULE__, action, [conn, conn.params])

    def login(conn, %{"name" => name}) do
      conn
      |> put_session(:current_user, %{id: 1, name: name, password_hash: "hash-of-#{name}"})
      |> text("ok")
    end

    def form(conn, _params), do: text(conn, CSRFProtection.get_csrf_token())
    def any(conn, _params), do: text(conn, "ok")

    def script(conn, _params) do
      conn |> put_resp_content_type("application/javascript") |> send_resp(200, "secret()")
    end
  end

  # Two routers, because a router can hold one `http_dashboard/1`.
  # `DocumentedRouter` has the pipeline of the README, the guide and the installer;
  # `BrowserRouter` has the one of a generated Phoenix application.
  for {router, browser?} <- [
        {__MODULE__.DocumentedRouter, false},
        {__MODULE__.BrowserRouter, true}
      ] do
    defmodule router do
      @moduledoc false
      use Phoenix.Router
      import Monitorex.Router
      import Phoenix.LiveView.Router

      alias Monitorex.BrowserApp.HostController

      pipeline :dashboard do
        plug(:accepts, if(browser?, do: ["html"], else: ["html", "json"]))
        plug(:fetch_session)
        plug(:fetch_live_flash)

        if browser? do
          plug(:protect_from_forgery)
          plug(:put_secure_browser_headers)
        end
      end

      pipeline :host do
        plug(:fetch_session)
        plug(:protect_from_forgery)
      end

      scope "/" do
        pipe_through(:host)
        get("/login/:name", HostController, :login)
        get("/form", HostController, :form)
        post("/form", HostController, :any)
        get("/host.js", HostController, :script)
      end

      scope "/" do
        match(:*, "/any/*path", HostController, :any)
      end

      scope "/monitoring" do
        pipe_through(:dashboard)
        http_dashboard()
      end
    end
  end

  defmodule SwitchResolver do
    @moduledoc "Gives everyone the access level that `:browser_app_access` holds."
    @behaviour Monitorex.Resolver

    @impl true
    def resolve_user(_conn), do: %{id: 1}
    @impl true
    def resolve_access(_user), do: Application.fetch_env!(:monitorex, :browser_app_access)
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :monitorex

    @session [store: :cookie, key: "_browser_app", signing_salt: "browser_app"]

    socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])

    plug(Plug.Parsers, parsers: [:urlencoded], pass: ["*/*"])
    plug(Plug.Session, @session)
    plug(:route)

    defp route(conn, _opts) do
      router = Application.fetch_env!(:monitorex, :browser_app_router)
      router.call(conn, router.init([]))
    end
  end

  @doc """
  Child spec options that start the endpoint on a free port of 127.0.0.1.
  """
  def endpoint_options do
    [
      adapter: Bandit.PhoenixAdapter,
      server: true,
      http: [ip: {127, 0, 0, 1}, port: 0],
      live_view: [signing_salt: "browser_app_salt"],
      secret_key_base: String.duplicate("b", 64),
      check_origin: false,
      render_errors: [formats: [html: Monitorex.BrowserApp.ErrorView], layout: false]
    ]
  end

  defmodule ErrorView do
    @moduledoc false
    def render(template, _assigns), do: "error page #{template}"
  end
end
