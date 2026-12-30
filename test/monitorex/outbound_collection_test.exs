defmodule Monitorex.OutboundCollectionTest do
  @moduledoc """
  Sends requests through the real Tesla, Req and Finch. Hand-built telemetry
  metadata hides what the clients really send.
  """
  use Monitorex.CollectorCase, async: false

  alias Monitorex.Collector
  alias Monitorex.Storage
  alias Monitorex.TestHttpServer
  alias Tesla.Multipart

  @finch __MODULE__.Finch
  @dedup [sources: [:tesla, :finch], clients: [:tesla, :finch]]
  @tesla_only [sources: [:tesla], clients: []]
  @refused "http://127.0.0.1:1"

  setup do
    start_supervised!({Finch, name: @finch})
    :ok
  end

  defp tesla(middleware \\ [Tesla.Middleware.Telemetry], opts \\ []) do
    Tesla.client(middleware, {Tesla.Adapter.Finch, [name: @finch] ++ opts})
  end

  defp finch(method \\ :get, url, headers \\ [], body \\ nil) do
    method |> Finch.build(url, headers, body) |> Finch.request(@finch)
  end

  describe "deduplication of Tesla on Finch" do
    @describetag monitorex: @dedup

    test "records a Tesla request once" do
      url = TestHttpServer.start(200)
      assert {:ok, %{status: 200}} = Tesla.get(tesla(), url <> "/orders")

      assert [%{method: "GET", path: "/orders", status: 200}] = recent_outbound()
      assert host_counts() == %{"127.0.0.1" => {1, 0}}
    end

    test "records Finch requests of the same process next to it" do
      url = TestHttpServer.start(200)
      assert {:ok, _} = Tesla.get(tesla(), url <> "/orders")
      assert {:ok, _} = finch(url <> "/orders")
      assert {:ok, _} = Tesla.get(tesla(), url <> "/orders")

      assert host_counts() == %{"127.0.0.1" => {3, 0}}
    end

    test "records a failed Tesla request once, as an error of its host" do
      assert {:error, :econnrefused} = Tesla.get(tesla(), @refused <> "/down")
      assert host_counts() == %{"127.0.0.1" => {1, 1}}

      # The URL that Tesla reports for a failed request is not complete here
      client = tesla([Tesla.Middleware.Telemetry, {Tesla.Middleware.BaseUrl, @refused}])
      assert {:error, :econnrefused} = Tesla.get(client, "/down")
      assert host_counts() == %{"127.0.0.1" => {2, 2}}
    end

    test "records a Tesla request that never reached Finch" do
      broken = fn _env -> {:error, :circuit_open} end
      client = Tesla.client([Tesla.Middleware.Telemetry], broken)
      assert {:error, :circuit_open} = Tesla.get(client, "http://broken.example.com/x")

      assert host_counts() == %{"broken.example.com" => {1, 1}}
    end

    test "records requests to other hosts that a Tesla request makes" do
      other = "http://localhost:#{URI.parse(TestHttpServer.start(200)).port}/token"

      adapter = fn env ->
        {:ok, _} = finch(other)
        {:ok, %{env | status: 200}}
      end

      client = Tesla.client([Tesla.Middleware.Telemetry], adapter)
      assert {:ok, _} = Tesla.get(client, "http://api.example.com/x")

      assert host_counts() == %{"localhost" => {1, 0}, "api.example.com" => {1, 0}}
    end

    test "records a streamed Tesla response once" do
      url = TestHttpServer.start(200, "chunk")
      # Finch runs in another process here
      assert {:ok, env} = Tesla.get(tesla([Tesla.Middleware.Telemetry], response: :stream), url)
      assert Enum.join(env.body) == "chunk"

      assert [%{status: 200}] = recent_outbound()
    end

    @tag monitorex: [sources: [:tesla, :finch], clients: []]
    test "is off without the :clients setting" do
      assert {:ok, _} = Tesla.get(tesla(), TestHttpServer.start(200))
      assert host_counts() == %{"127.0.0.1" => {2, 0}}
    end
  end

  describe "Tesla" do
    @describetag monitorex: @tesla_only

    test "counts a request that failed to connect as an error" do
      assert {:error, :econnrefused} = Tesla.get(tesla(), @refused <> "/down")

      assert [%{status: nil, status_class: :server_error, error: ":econnrefused"} = event] =
               recent_outbound()

      assert event.response_headers == nil
      assert host_counts() == %{"127.0.0.1" => {1, 1}}
    end

    # Middlewares return errors that hold the response, or the request
    test "does not store the headers and bodies of an error" do
      env = %Tesla.Env{headers: [{"authorization", "Bearer s3cret"}], body: "s3cret"}
      decode_error = {Tesla.Middleware.JSON, :decode, %Jason.DecodeError{data: "s3cret"}}

      for {error, text} <- [
            {env, "Tesla.Env"},
            {%Tesla.Error{env: env, reason: :timeout}, "Tesla.Error: :timeout"},
            {decode_error, "{Tesla.Middleware.JSON, :decode, Jason.DecodeError}"},
            {"no route to http://user:s3cret@api.example.com",
             ~s("no route to http://api.example.com")}
          ] do
        client = Tesla.client([Tesla.Middleware.Telemetry], fn _env -> {:error, error} end)
        assert {:error, ^error} = Tesla.get(client, "http://api.example.com/")
        assert [%{error: ^text} | _] = Enum.sort_by(recent_outbound(), & &1.timestamp, :desc)
      end

      refute inspect(recent_outbound()) =~ "s3cret"
    end

    test "records the headers that were sent as request headers" do
      headers = [{"x-mark", "m1"}, {"authorization", "Bearer s3cret"}]
      assert {:ok, _} = Tesla.get(tesla(), TestHttpServer.start(200), headers: headers)

      assert [event] = recent_outbound()

      assert event.request_headers == [
               {"x-mark", "m1"},
               {"authorization", "••••redacted••••"}
             ]

      assert {"content-type", "text/plain"} in event.response_headers
      refute List.keymember?(event.response_headers, "x-mark", 0)
    end

    @tag monitorex: @tesla_only ++ [store_request_body: true, store_response_body: true]
    test "stores the bodies when enabled" do
      url = TestHttpServer.start(200, "pong")
      assert {:ok, _} = Tesla.post(tesla(), url, ["pi", "ng"])
      assert [%{request_body: "ping", response_body: "pong"}] = recent_outbound()
    end

    test "does not store the bodies by default" do
      assert {:ok, _} = Tesla.post(tesla(), TestHttpServer.start(200, "pong"), "ping")
      assert [%{request_body: nil, response_body: nil}] = recent_outbound()
    end

    @tag monitorex: @tesla_only ++ [slow_request_threshold_ms: 1]
    test "keeps the bodies of slow requests" do
      slow = fn env ->
        Process.sleep(5)
        {:ok, %{env | status: 200, body: "pong"}}
      end

      client = Tesla.client([Tesla.Middleware.Telemetry], slow)
      assert {:ok, _} = Tesla.post(client, "http://api.example.com/", "ping")
      assert [%{slow: true, request_body: "ping", response_body: "pong"}] = recent_outbound()
    end

    @tag monitorex: @tesla_only ++ [store_request_body: true, store_response_body: true]
    test "records a request whose bodies are not text" do
      decoded = fn env -> {:ok, %{env | status: 200, body: %{"a" => 1}}} end
      client = Tesla.client([Tesla.Middleware.Telemetry], decoded)
      multipart = Multipart.add_field(Multipart.new(), "a", "1")
      assert {:ok, _} = Tesla.post(client, "http://api.example.com/", multipart)
      assert [%{status: 200, request_body: nil, response_body: nil}] = recent_outbound()
    end
  end

  describe "streamed responses" do
    @describetag monitorex: [sources: [:finch], clients: []]

    @tag :tmp_dir
    test "are recorded with their status", %{tmp_dir: dir} do
      url = TestHttpServer.start(404, "gone")
      options = [retry: false, headers: [{"x-mark", "m1"}]]

      assert Req.get!(url, [into: File.stream!(Path.join(dir, "out"))] ++ options).status == 404
      assert Req.get!(url, [into: []] ++ options).status == 404
      keep = fn {:data, data}, {req, resp} -> {:cont, {req, %{resp | body: data}}} end
      assert Req.get!(url, [into: keep] ++ options).status == 404
      assert {:ok, nil} = Finch.stream(Finch.build(:get, url), @finch, nil, fn _, _ -> nil end)

      events = recent_outbound()
      assert length(events) == 4

      for event <- events do
        assert %{status: 404, status_class: :client_error} = event
        assert {"content-type", "text/plain"} in event.response_headers
      end

      assert host_counts() == %{"127.0.0.1" => {4, 4}}
    end

    test "do not pass their status on to a later request that fails" do
      ignore = fn _, _ -> nil end
      url = TestHttpServer.start(404)
      assert {:ok, nil} = Finch.stream(Finch.build(:get, url), @finch, nil, ignore)
      assert {:error, _, nil} = Finch.stream(Finch.build(:get, @refused), @finch, nil, ignore)

      assert recent_outbound() |> Enum.map(& &1.status) |> Enum.sort() == [404, nil]
    end
  end

  describe "a request whose accumulator is not a response" do
    @describetag monitorex: [sources: [:finch], clients: []]

    defp assert_still_recording(url) do
      ids = Enum.map(:telemetry.list_handlers([:finch, :request, :stop]), & &1.id)
      assert {Collector, :finch} in ids

      before = length(recent_outbound())
      assert {:ok, _} = finch(url <> "/next")
      assert length(recent_outbound()) == before + 1
    end

    test "does not stop the monitoring: decoded items in the body" do
      url = TestHttpServer.start(200, ~s({"a":1}))

      collect = fn {:data, data}, {req, resp} ->
        {:cont, {req, %{resp | body: [Jason.decode!(data)]}}}
      end

      assert Req.get!(url, into: collect).body == [%{"a" => 1}]
      assert [%{status: 200}] = recent_outbound()
      assert_still_recording(url)
    end

    @tag monitorex: [
           sources: [:finch],
           clients: [],
           store_response_body: true,
           slow_request_threshold_ms: 1
         ]
    test "does not stop the monitoring: decoded items in a body that is stored" do
      url = TestHttpServer.start(200, ~s({"a":1}))

      collect = fn {:data, data}, {req, resp} ->
        Process.sleep(5)
        {:cont, {req, %{resp | body: [Jason.decode!(data)]}}}
      end

      assert Req.get!(url, into: collect).body == [%{"a" => 1}]
      assert [%{status: 200, slow: true, response_body: nil}] = recent_outbound()
      assert_still_recording(url)
    end

    test "does not stop the monitoring: headers in a map" do
      url = TestHttpServer.start(200)

      collect = fn
        {:status, status}, acc -> Map.put(acc, :status, status)
        {:headers, headers}, acc -> Map.put(acc, :headers, Map.new(headers))
        {:data, _data}, acc -> acc
      end

      assert {:ok, %{status: 200}} = Finch.stream(Finch.build(:get, url), @finch, %{}, collect)

      assert [%{status: 200, response_headers: headers}] = recent_outbound()
      assert {"content-type", "text/plain"} in headers
      assert_still_recording(url)
    end
  end

  describe "path normalisation" do
    @describetag monitorex: @dedup

    test "groups the paths of Finch, Req and Tesla in the same way" do
      url = TestHttpServer.start(200)
      assert {:ok, _} = finch(url <> "/users/1")
      assert Req.get!(url <> "/users/2").status == 200
      assert {:ok, _} = Tesla.get(tesla(), url <> "/users/3")

      assert endpoints() == %{"/users/:id" => 3}
      # The event still tells which user it was
      assert Enum.any?(recent_outbound(), &(&1.full_url == url <> "/users/1"))
    end

    test "keeps ordinary words apart" do
      url = TestHttpServer.start(200)
      for path <- ~w(/customers /products /invoices), do: Tesla.get(tesla(), url <> path)

      assert endpoints() == %{"/customers" => 1, "/products" => 1, "/invoices" => 1}
    end

    @tag monitorex: @dedup ++ [max_endpoints_per_host: 2]
    test "counts the endpoints of a host over the limit together" do
      url = TestHttpServer.start(200)
      for path <- ~w(/a /b /c /d /a), do: {:ok, _} = finch(url <> path)
      assert {:ok, _} = finch(String.replace(url, "127.0.0.1", "localhost") <> "/c")

      assert endpoints() == %{"/a" => 2, "/b" => 1, "/:other" => 2}
      assert [%{path: "/c"}] = Storage.list_endpoints_for_host("localhost")
    end

    defp endpoints do
      sync()
      Map.new(Storage.list_endpoints_for_host("127.0.0.1"), &{&1.path, &1.requests})
    end
  end
end
