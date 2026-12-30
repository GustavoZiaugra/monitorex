defmodule Monitorex.Resolver do
  @moduledoc """
  Behaviour for resolving the current user and their access level in the
  Monitorex dashboard.

  Implement this module in your application and configure it via:

      config :monitorex, :resolver, MyApp.MonitorexResolver

  ## Callbacks

    * `resolve_user/1` — receives the `Plug.Conn.t()` of the request, with the
      session, and returns the user (any shape). The user is stored in the
      LiveView socket assigns as `:current_user`. It is also part of the page, in
      encrypted form, so return a small map with only what `resolve_access/1`
      needs.

    * `resolve_access/1` — receives the user returned by `resolve_user/1` and
      returns one of:
        * `:all` — full access (read + write)
        * `:read_only` — read-only access: the user sees every page and can
          export, but cannot acknowledge or snooze alerts
        * `{:forbidden, path}` — redirect user to the given path

    * `resolve_refresh/1` — optional and never called. It exists so that modules
      which define it keep compiling.

  ## What it protects

  The resolver decides about the dashboard pages and the exports. It does not
  apply to the REST API and the health check, see `Monitorex.Router`.

  ## Sessions that end

  `resolve_user/1` runs when a page is requested. An open page keeps its user
  until it is loaded again, also after a logout in another tab.
  `resolve_access/1` runs each time the page connects or navigates, and every 2
  seconds while the page is open. To react to a logout or a blocked account, look up
  the current state there. It should be fast.
  """

  @doc """
  Resolves the current user from the Plug connection of the request.
  """
  @callback resolve_user(conn :: Plug.Conn.t()) :: map()

  @doc """
  Resolves the access level for the given user.

  Returns `:all`, `:read_only`, or `{:forbidden, redirect_path}`.
  """
  @callback resolve_access(user :: map()) :: :all | :read_only | {:forbidden, String.t()}

  @doc """
  Not called. Kept so that modules which define it keep compiling.
  """
  @callback resolve_refresh(conn :: Plug.Conn.t()) :: Plug.Conn.t()

  @optional_callbacks resolve_refresh: 1
end
