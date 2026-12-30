defmodule Monitorex.CSRFProtection do
  @moduledoc false
  # Runs `Plug.CSRFProtection` for the dashboard, whatever the pipeline of the host
  # application does. Without it the token in the page is not the one of the
  # session, and the LiveView socket refuses the connection. A second run after
  # `protect_from_forgery` changes nothing.

  @behaviour Plug

  alias Plug.Conn
  alias Plug.CSRFProtection

  @impl true
  def init(opts), do: CSRFProtection.init(opts)

  @impl true
  def call(%Conn{private: %{plug_session_fetch: _}} = conn, opts) do
    conn |> Conn.fetch_session() |> CSRFProtection.call(opts)
  end

  # The endpoint has no `Plug.Session`, so there is no session to protect
  def call(conn, _opts), do: conn
end
