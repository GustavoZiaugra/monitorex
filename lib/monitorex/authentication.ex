defmodule Monitorex.Authentication do
  @moduledoc """
  Phoenix LiveView `on_mount` hook for the Monitorex dashboard.

  Asks the configured `Monitorex.Resolver` for the user of the request and for
  their access level, and enforces that level. The exports use the same rules.

  `c:Monitorex.Resolver.resolve_user/1` runs while the page is requested, with the
  `Plug.Conn` of that request. The LiveView connects later over a WebSocket, where
  there is no `Plug.Conn`, so the page carries the user to it in encrypted form.
  `c:Monitorex.Resolver.resolve_access/1` runs on every mount, and each time that an
  open page updates itself.

  If the session of your application contains a map under `"monitorex_user"`, that
  map is the user, and `resolve_user/1` is not called.

  ## Configuration

      config :monitorex, :resolver, MyApp.MonitorexResolver

  If no resolver is configured, a default that grants `:all` access is used.
  """

  import Phoenix.LiveView
  import Phoenix.Component

  alias Phoenix.Token
  alias Plug.Conn

  @token_key "monitorex_user_token"
  @token_salt "monitorex user"

  @doc false
  def on_mount(:default, _params, session, socket) do
    user = user_from_session(session, socket)

    # `:current_user` can be replaced by a hook of the application
    socket
    |> assign(:current_user, user)
    |> assign(:monitorex_user, user)
    |> check_access()
  end

  @doc false
  # Asks again for the access of the user of an open page, which shows new data
  # without being mounted again
  def check_access(%{assigns: %{monitorex_user: user}} = socket) do
    case resolve_access(user) do
      :all ->
        {:cont,
         if(socket.assigns[:read_only], do: assign(socket, :read_only, false), else: socket)}

      :read_only ->
        {:cont, assign(socket, :read_only, true)}

      {:forbidden, path} ->
        {:halt, redirect(socket, to: path)}
    end
  end

  # Mounted without the hook of this module
  def check_access(socket), do: {:cont, socket}

  @doc false
  # The part of the LiveView session that tells `on_mount/4` who made the request.
  # The LiveView session is signed but readable in the page, hence the encryption.
  # It does not expire by itself: the LiveView session around it does.
  @spec session(Conn.t()) :: %{optional(String.t()) => String.t()}
  def session(%Conn{private: %{phoenix_endpoint: endpoint}} = conn) do
    %{@token_key => Token.encrypt(endpoint, @token_salt, resolve_user(conn))}
  end

  def session(%Conn{}), do: %{}

  @doc false
  # The access level of the user who makes the request
  @spec access(Conn.t()) :: :all | :read_only | {:forbidden, String.t()}
  def access(%Conn{} = conn), do: conn |> resolve_user() |> resolve_access()

  defp user_from_session(%{@token_key => token}, socket) do
    {:ok, user} = Token.decrypt(socket.endpoint, @token_salt, token, max_age: :infinity)
    user
  end

  defp user_from_session(%{"monitorex_user" => %{} = user}, _socket), do: user

  # A `live_session` that does not use `Monitorex.MountOptions.session/3`. The
  # resolver gets a request with an empty session, as from a visitor.
  defp user_from_session(_session, _socket) do
    resolve_user(%Conn{private: %{plug_session: %{}, plug_session_fetch: :done}})
  end

  defp resolve_user(%Conn{private: %{plug_session: %{"monitorex_user" => %{} = user}}}), do: user
  defp resolve_user(conn), do: resolver().resolve_user(conn)

  defp resolve_access(user) do
    case resolver().resolve_access(user) do
      access when access in [:all, :read_only] -> access
      {:forbidden, path} when is_binary(path) -> {:forbidden, path}
      {:forbidden, _path} -> {:forbidden, "/"}
    end
  end

  defp resolver, do: Application.get_env(:monitorex, :resolver, Monitorex.Resolver.Default)
end
