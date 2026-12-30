defmodule Monitorex.HTMLFormat do
  @moduledoc false
  # The pages exist only as HTML. The documented pipeline also accepts JSON, for the
  # health check, and LiveView would try to render a page as JSON for such a request.

  @behaviour Plug

  alias Phoenix.Controller

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts), do: Controller.put_format(conn, "html")
end
