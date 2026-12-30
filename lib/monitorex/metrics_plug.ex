defmodule Monitorex.MetricsPlug do
  @moduledoc """
  Plug that serves the metrics of `Monitorex.PrometheusExporter` to a Prometheus
  server.

  > #### Security {: .warning}
  >
  > The metrics contain the names of the hosts that your application calls, request
  > paths and the names of consumers. As with the REST API, only the pipeline of the
  > scope protects them. A `Monitorex.Resolver` does not.

  `Monitorex.Router.http_dashboard/1` mounts it at `/monitorex/metrics`, unless the
  REST API is disabled. See its `:metrics_path` option.

  ## Usage

  To protect the metrics separately from the dashboard, mount the plug in a scope of
  your own, above the scope of the dashboard:

      scope "/" do
        pipe_through :metrics_auth
        get "/monitorex/metrics", Monitorex.MetricsPlug, []
      end
  """

  @behaviour Plug

  import Plug.Conn

  alias Monitorex.PrometheusExporter

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn
    |> put_resp_header("content-type", "text/plain; version=0.0.4; charset=utf-8")
    |> send_resp(200, PrometheusExporter.format() <> "\n")
  end
end
