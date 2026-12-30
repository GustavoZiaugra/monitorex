defmodule Monitorex.Router do
  @moduledoc """
  Router macros for embedding the Monitorex dashboard in your Phoenix application.

  ## Usage

      defmodule MyAppWeb.Router do
        use MyAppWeb, :router
        import Monitorex.Router

        pipeline :monitoring do
          plug :accepts, ["html"]
          plug :fetch_session
          plug :fetch_live_flash
        end

        scope "/monitorex" do
          pipe_through :monitoring
          http_dashboard []
        end
      end

  Any pipeline that fetches the session works, including the `:browser` pipeline
  of a Phoenix application. The dashboard adds CSRF protection to its own pages,
  because the LiveView socket only accepts connections that send the CSRF token of
  the session. It does not matter whether the pipeline already contains
  `:protect_from_forgery`.

  ## Access

  | Routes | Protected by |
  |---|---|
  | Pages | pipeline, `Monitorex.Resolver`, `:on_mount` hooks |
  | `/export/:page/:format` | pipeline, `Monitorex.Resolver` |
  | REST API, health check | pipeline only |

  An `:on_mount` hook of your own does not run for the exports. If it decides who
  may see the dashboard, also configure a `Monitorex.Resolver` or put a plug with
  the same check in the pipeline.
  """

  @doc """
  Defines the Monitorex HTTP dashboard routes.

  ## Options

    * `:live_view` — module to use as the dashboard LiveView (default: `Monitorex.DashboardLive`)
    * `:layout` — root layout module (default: `{Monitorex.Layouts, :root}`)
    * `:assets_path` — asset mount path (default: `"/dashboard-assets"`)
    * `:socket_path` — LiveSocket path of the host application's
      `Phoenix.LiveView.Socket` endpoint (default: `"/live"`)
    * `:on_mount` — additional on_mount hooks. The default is
      `[Monitorex.Authentication, Monitorex.MountOptions]`. If you override
      this option you **must include both** `Monitorex.Authentication` (auth)
      and `Monitorex.MountOptions` (which assigns the mount prefix, assets path
      and socket path to the socket for the root layout); omitting
      `Monitorex.MountOptions` leaves the layout with its default unprefixed
      hrefs and `/live` socket path.
    * `:api_path` — API mount path (default: `"/api"`). Set to `nil` or `false` to disable the REST API entirely.

  ## Example

      http_dashboard live_view: MyApp.CustomLive

  This generates:

      get "/monitorex/health", Monitorex.HealthPlug, :call
      get "/dashboard-assets/*path", Monitorex.Assets, :call

      # REST API (outside live_session, no auth)
      forward "/api", Monitorex.ApiPlug

      # The following routes also have CSRF protection

      # Exports (same access as the dashboard, see `Monitorex.Resolver`)
      get "/export/:page/:format", Monitorex.ExportPlug, :call

      live_session :monitorex_dashboard,
        root_layout: {Monitorex.Layouts, :root},
        on_mount: [Monitorex.Authentication, Monitorex.MountOptions],
        session: {Monitorex.MountOptions, :session, ["/dashboard-assets", "/live"]} do
        live "/", Monitorex.DashboardLive, :index
        live "/:page", Monitorex.DashboardLive, :index
        live "/:page/:host", Monitorex.DashboardLive, :index
      end
  """
  defmacro http_dashboard(opts \\ []) do
    live_view = Keyword.get(opts, :live_view, Monitorex.DashboardLive)
    layout = Keyword.get(opts, :layout, {Monitorex.Layouts, :root})
    assets_path = Keyword.get(opts, :assets_path, "/dashboard-assets")
    socket_path = Keyword.get(opts, :socket_path, "/live")
    health_path = Keyword.get(opts, :health_path, "/monitorex/health")
    on_mount = Keyword.get(opts, :on_mount, [Monitorex.Authentication, Monitorex.MountOptions])
    api_path = Keyword.get(opts, :api_path, "/api")

    api_forward =
      if api_path not in [nil, false] do
        quote do
          # REST API (separate pipeline, no auth)
          forward(unquote(api_path), Monitorex.ApiPlug)
        end
      end

    quote do
      import Phoenix.LiveView.Router

      # Health check endpoint (no auth)
      get(unquote(health_path), Monitorex.HealthPlug, :call)

      # Register asset routes
      get(unquote(assets_path <> "/*path"), Monitorex.Assets, :call)

      unquote(api_forward)

      scope "/" do
        pipe_through(Monitorex.CSRFProtection)

        # Downloadable CSV/JSON, for the users that the resolver lets in
        get("/export/:page/:format", Monitorex.ExportPlug, :call)

        # Define the live session with root layout and authentication
        live_session :monitorex_dashboard,
          root_layout: unquote(layout),
          on_mount: unquote(on_mount),
          session:
            {Monitorex.MountOptions, :session, [unquote(assets_path), unquote(socket_path)]} do
          live("/", unquote(live_view), :index)
          live("/:page", unquote(live_view), :index)
          live("/:page/:host", unquote(live_view), :index)
        end
      end
    end
  end
end
