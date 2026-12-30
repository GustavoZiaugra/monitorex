defmodule Monitorex.PrometheusExporter do
  @moduledoc """
  Exports Monitorex metrics in Prometheus text format (plain text, no deps).

  Reads from the configured storage backend, without side effects.
  Designed for scraping by Prometheus or the Datadog agent, see
  `Monitorex.MetricsPlug`.

  ## Usage

      iex> Monitorex.PrometheusExporter.format()
      "# HELP monitorex_requests_total ..."

  The output is a string in Prometheus exposition format:
  https://prometheus.io/docs/instrumenting/exposition_formats/
  """

  alias Monitorex.Storage

  @tables ~w(monitorex_outbound_hosts monitorex_outbound_endpoints
             monitorex_outbound_recent monitorex_outbound_duration_samples
             monitorex_inbound_routes monitorex_inbound_consumers
             monitorex_inbound_recent monitorex_inbound_duration_samples)a

  @doc """
  Returns the full Prometheus metrics text.
  """
  def format do
    hosts = Storage.list_hosts()

    [
      header(),
      "# HELP monitorex_requests_total Total requests by host, endpoint, route and consumer",
      "# TYPE monitorex_requests_total counter",
      host_request_metrics(hosts),
      endpoint_request_metrics(),
      route_request_metrics(),
      consumer_request_metrics(),
      "",
      "# HELP monitorex_errors_total Total errors by host",
      "# TYPE monitorex_errors_total counter",
      host_error_metrics(hosts),
      "",
      "# HELP monitorex_latency_seconds Request latency in seconds",
      "# TYPE monitorex_latency_seconds gauge",
      host_latency_metrics(hosts),
      "",
      "# HELP monitorex_events_recent Number of stored events",
      "# TYPE monitorex_events_recent gauge",
      ring_buffer_metrics(),
      "",
      "# HELP monitorex_ets_size ETS table size in entries",
      "# TYPE monitorex_ets_size gauge",
      ets_size_metrics(),
      ""
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp header do
    "# HELP monitorex_collector_info Monitorex collector metadata\n" <>
      "# TYPE monitorex_collector_info gauge\n" <>
      "monitorex_collector_info{version=\"#{Application.spec(:monitorex, :vsn) || "unknown"}\"} 1"
  end

  # ── Host metrics ──

  defp host_request_metrics(hosts) do
    Enum.map_join(hosts, fn host ->
      "monitorex_requests_total{host=\"#{escape(host.host)}\",direction=\"outbound\"} #{host.requests}\n"
    end)
  end

  defp host_error_metrics(hosts) do
    Enum.map_join(hosts, fn host ->
      "monitorex_errors_total{host=\"#{escape(host.host)}\",direction=\"outbound\"} #{host.errors}\n"
    end)
  end

  defp host_latency_metrics(hosts) do
    for host <- hosts, quantile <- [:p50, :p95, :p99], ms = host[quantile], into: "" do
      "monitorex_latency_seconds{host=\"#{escape(host.host)}\",quantile=\"#{quantile}\"} #{ms / 1000}\n"
    end
  end

  # ── Endpoint metrics ──

  defp endpoint_request_metrics do
    Enum.map_join(Storage.list_endpoints(), fn endpoint ->
      "monitorex_requests_total{host=\"#{escape(endpoint.host)}\",path=\"#{escape(endpoint.path)}\",direction=\"outbound\",resource=\"endpoint\"} #{endpoint.requests}\n"
    end)
  end

  # ── Route metrics ──

  defp route_request_metrics do
    Enum.map_join(Storage.list_routes(), fn route ->
      "monitorex_requests_total{method=\"#{escape(route.method)}\",path=\"#{escape(route.path)}\",direction=\"inbound\",resource=\"route\"} #{route.requests}\n"
    end)
  end

  # ── Consumer metrics ──

  defp consumer_request_metrics do
    Enum.map_join(Storage.list_consumers(), fn consumer ->
      "monitorex_requests_total{consumer=\"#{escape(consumer.consumer)}\",direction=\"inbound\",resource=\"consumer\"} #{consumer.requests}\n"
    end)
  end

  # ── Event count metrics ──

  defp ring_buffer_metrics do
    "monitorex_events_recent{direction=\"outbound\"} #{Storage.count_recent_outbound()}\n" <>
      "monitorex_events_recent{direction=\"inbound\"} #{Storage.count_recent_inbound()}"
  end

  # ── ETS table size metrics ──

  defp ets_size_metrics do
    Enum.map_join(@tables, "\n", fn table ->
      name = String.replace(Atom.to_string(table), "monitorex_", "")
      size = ets_size(table)
      "monitorex_ets_size{table=\"#{name}\"} #{size}"
    end)
  end

  # ── Helpers ──

  defp ets_size(table) do
    case :ets.info(table, :size) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp escape(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace("\n", "\\n")
  end

  defp escape(_), do: ""
end
