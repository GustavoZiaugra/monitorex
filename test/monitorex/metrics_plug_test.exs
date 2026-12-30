defmodule Monitorex.MetricsPlugTest do
  use ExUnit.Case, async: false

  alias Monitorex.{LiveComponentFixtures, TestRouter}
  alias Plug.{Conn, Test}

  setup do
    # Without :phoenix, so that the Collector does not record the requests of the test,
    # and with its own tables, which outlive the test
    restart = fn ->
      Application.stop(:monitorex)
      {:ok, _} = Application.ensure_all_started(:monitorex)
    end

    Application.put_env(:monitorex, :sources, [])
    restart.()

    on_exit(fn ->
      Application.delete_env(:monitorex, :sources)
      restart.()
    end)
  end

  defp get(router, path, accept) do
    :get
    |> Test.conn(path)
    |> Conn.put_req_header("accept", accept)
    |> router.call(router.init([]))
  end

  test "GET /monitorex/metrics serves the metrics to a Prometheus server" do
    LiveComponentFixtures.insert_outbound_event(host: "api.example.com", status: 500)
    LiveComponentFixtures.insert_inbound_event()

    # The header that Prometheus sends
    accept = "text/plain;version=0.0.4;q=0.5,*/*;q=0.1"
    conn = get(TestRouter, "/monitorex/metrics", accept)

    assert conn.status == 200

    assert ["text/plain; version=0.0.4; charset=utf-8"] =
             Conn.get_resp_header(conn, "content-type")

    # Unlike the REST API, it is not made available to the scripts of other sites
    assert Conn.get_resp_header(conn, "access-control-allow-origin") == []

    assert conn.resp_body =~
             ~s(monitorex_requests_total{host="api.example.com",direction="outbound"} 1\n)

    assert String.ends_with?(conn.resp_body, "\n")
    assert_exposition_format(conn.resp_body)
  end

  # https://prometheus.io/docs/instrumenting/exposition_formats/
  defp assert_exposition_format(body) do
    label = ~S/[a-zA-Z_]\w*="(?:[^"\\\n]|\\.)*"/
    sample = ~r/^([a-zA-Z_:][\w:]*)(?:\{#{label}(?:,#{label})*\})? -?[\d.]+(?:e[+-]?\d+)?$/

    {types, _} =
      body
      |> String.split("\n", trim: true)
      |> Enum.reduce({[], nil}, fn
        "# HELP " <> _, acc ->
          acc

        "# TYPE " <> type, {types, _current} ->
          [name, _type] = String.split(type, " ")
          {[name | types], name}

        line, {types, current} ->
          assert [_, ^current] = Regex.run(sample, line), "not a sample of #{current}: #{line}"
          {types, current}
      end)

    assert types == Enum.uniq(types)
  end
end
