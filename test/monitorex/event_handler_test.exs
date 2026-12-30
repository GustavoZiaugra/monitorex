defmodule Monitorex.EventHandlerTest do
  use ExUnit.Case, async: true

  alias Monitorex.Event
  alias Monitorex.EventHandler
  alias Plug.Test

  # ── Event struct and helper functions ──

  describe "Event struct" do
    test "has all expected fields" do
      event = %Event{}
      assert Map.has_key?(event, :source)
      assert Map.has_key?(event, :direction)
      assert Map.has_key?(event, :method)
      assert Map.has_key?(event, :host)
      assert Map.has_key?(event, :path)
      assert Map.has_key?(event, :full_url)
      assert Map.has_key?(event, :status)
      assert Map.has_key?(event, :status_class)
      assert Map.has_key?(event, :duration_ms)
      assert Map.has_key?(event, :consumer)
      assert Map.has_key?(event, :error)
      assert Map.has_key?(event, :timestamp)
      assert Map.has_key?(event, :dedup_key)
    end
  end

  describe "classify_status/1" do
    test "classifies 2xx as :success" do
      assert Event.classify_status(200) == :success
      assert Event.classify_status(201) == :success
      assert Event.classify_status(204) == :success
    end

    test "classifies 3xx as :redirect" do
      assert Event.classify_status(301) == :redirect
      assert Event.classify_status(302) == :redirect
      assert Event.classify_status(304) == :redirect
    end

    test "classifies 4xx as :client_error" do
      assert Event.classify_status(400) == :client_error
      assert Event.classify_status(404) == :client_error
      assert Event.classify_status(429) == :client_error
    end

    test "classifies 5xx as :server_error" do
      assert Event.classify_status(500) == :server_error
      assert Event.classify_status(502) == :server_error
      assert Event.classify_status(503) == :server_error
    end
  end

  describe "duration_ms/1" do
    test "converts native time to milliseconds" do
      ms = Event.duration_ms(1_000_000)
      assert is_float(ms)
      assert_in_delta ms, 1.0, 0.01
    end

    test "returns 0.0 for zero duration" do
      assert Event.duration_ms(0) == 0.0
    end

    test "handles fractional milliseconds" do
      ms = Event.duration_ms(500)
      assert is_float(ms)
      assert ms < 1.0
    end
  end

  describe "normalize_method/1" do
    test "converts atom :get to \"GET\"" do
      assert Event.normalize_method(:get) == "GET"
    end

    test "converts atom :post to \"POST\"" do
      assert Event.normalize_method(:post) == "POST"
    end

    test "converts atom :put to \"PUT\"" do
      assert Event.normalize_method(:put) == "PUT"
    end

    test "converts atom :delete to \"DELETE\"" do
      assert Event.normalize_method(:delete) == "DELETE"
    end

    test "handles already-uppercase strings" do
      assert Event.normalize_method("GET") == "GET"
    end

    test "handles lowercase strings" do
      assert Event.normalize_method("get") == "GET"
    end
  end

  describe "extract_host/1" do
    test "extracts host from URI struct" do
      uri = %URI{scheme: "https", host: "api.example.com", path: "/v1/test"}
      assert Event.extract_host(uri) == "api.example.com"
    end

    test "extracts host from URL string" do
      assert Event.extract_host("https://api.example.com/v1/test") == "api.example.com"
    end

    test "extracts host from URL string with port" do
      assert Event.extract_host("http://localhost:4000/health") == "localhost"
    end

    test "returns nil for URI with no host" do
      assert Event.extract_host(%URI{path: "/local"}) == nil
    end
  end

  # ── Tesla handler ──

  describe "handle_tesla_event/4" do
    test "parses modern Tesla env struct telemetry" do
      url = %URI{scheme: "https", host: "api.example.com", path: "/users/123", query: nil}
      pid = self()
      mono = System.monotonic_time()

      metadata = %{
        env: %{
          url: url,
          method: :get,
          status: 200,
          headers: [{"authorization", "secret"}]
        },
        pid: pid,
        monotonic_time: mono
      }

      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :tesla
      assert event.method == "GET"
      assert event.host == "api.example.com"
      assert event.status == 200
      assert event.dedup_key == {pid, mono}
    end

    test "parses Tesla telemetry into Event" do
      url = %URI{scheme: "https", host: "api.example.com", path: "/users/123", query: nil}
      pid = self()
      mono = System.monotonic_time()
      wall = System.system_time(:microsecond)

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        pid: pid,
        monotonic_time: mono
      }

      measurements = %{
        duration: 1_000_000
      }

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :tesla
      assert event.direction == :outbound
      assert event.method == "GET"
      assert event.host == "api.example.com"
      assert event.path == "/users/:id"
      assert String.contains?(event.full_url, "/users/:id")
      assert event.status == 200
      assert event.status_class == :success
      assert is_float(event.duration_ms)
      assert_in_delta event.duration_ms, 1.0, 0.01
      assert event.dedup_key == {pid, mono}
      # timestamp is now wall-clock microseconds, should be within 5s of our reference
      assert_in_delta event.timestamp, wall, 5_000_000
    end

    test "handles error status codes" do
      url = %URI{scheme: "https", host: "api.example.com", path: "/error", query: nil}

      metadata = %{
        url: url,
        method: :post,
        status: 500,
        pid: self(),
        monotonic_time: System.monotonic_time()
      }

      measurements = %{duration: 500_000}

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.status == 500
      assert event.status_class == :server_error
      assert event.method == "POST"
    end

    test "redacts sensitive query parameters" do
      url = %URI{
        scheme: "https",
        host: "api.example.com",
        path: "/data",
        query: "key=sk_live_secret&page=1"
      }

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time()
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert String.contains?(event.full_url, "page=1")

      assert String.contains?(event.full_url, "key=%5BREDACTED%5D") or
               String.contains?(event.full_url, "key=[REDACTED]")
    end

    test "redacts request and response headers" do
      url = %URI{scheme: "https", host: "api.example.com", path: "/data"}

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time(),
        req_headers: [{"authorization", "Bearer secret"}, {"accept", "application/json"}],
        resp_headers: [{"set-cookie", "session=abc"}, {"content-type", "application/json"}]
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_headers == [
               {"authorization", "••••redacted••••"},
               {"accept", "application/json"}
             ]

      assert event.response_headers == [
               {"set-cookie", "••••redacted••••"},
               {"content-type", "application/json"}
             ]
    end

    test "stores request and response bodies when enabled" do
      Application.put_env(:monitorex, :store_request_body, true)
      Application.put_env(:monitorex, :store_response_body, true)

      url = %URI{scheme: "https", host: "api.example.com", path: "/data"}

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time(),
        request_body: "req",
        response_body: "resp"
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_body == "req"
      assert event.response_body == "resp"

      Application.delete_env(:monitorex, :store_request_body)
      Application.delete_env(:monitorex, :store_response_body)
    end

    test "does not store bodies when disabled" do
      Application.put_env(:monitorex, :store_request_body, false)
      Application.put_env(:monitorex, :store_response_body, false)

      url = %URI{scheme: "https", host: "api.example.com", path: "/data"}

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time(),
        request_body: "req",
        response_body: "resp"
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_body == nil
      assert event.response_body == nil

      Application.delete_env(:monitorex, :store_request_body)
      Application.delete_env(:monitorex, :store_response_body)
    end
  end

  # ── Finch handler (legacy format) ──

  describe "handle_finch_event/4 — legacy format" do
    test "parses Finch telemetry with URI url into Event" do
      url = %URI{scheme: "https", host: "finch.example.com", path: "/v2/resource"}
      pid = self()
      mono = System.monotonic_time()

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        pid: pid,
        monotonic_time: mono
      }

      measurements = %{duration: 2_000_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :finch
      assert event.direction == :outbound
      assert event.method == "GET"
      assert event.host == "finch.example.com"
      assert event.path == "/v2/resource"
      assert event.status == 200
      assert event.status_class == :success
      assert event.dedup_key == {pid, mono}
    end

    test "parses Finch telemetry with string url into Event" do
      metadata = %{
        url: "https://finch.example.com/v2/resource/",
        method: "POST",
        status: 201,
        pid: self(),
        monotonic_time: System.monotonic_time()
      }

      measurements = %{duration: 1_500_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :finch
      assert event.method == "POST"
      assert event.host == "finch.example.com"
      assert event.status == 201
      assert event.status_class == :success
    end

    test "handles string method" do
      metadata = %{
        url: %URI{scheme: "https", host: "finch.example.com", path: "/test"},
        method: "get",
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time()
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.method == "GET"
    end

    test "redacts sensitive query params in Finch events" do
      metadata = %{
        url: "https://finch.example.com/auth?token=s3cr3t",
        method: :post,
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time()
      }

      measurements = %{duration: 500_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert String.contains?(event.full_url, "token=%5BREDACTED%5D") or
               String.contains?(event.full_url, "token=[REDACTED]")
    end

    test "redacts request and response headers" do
      metadata = %{
        url: %URI{scheme: "https", host: "finch.example.com", path: "/test"},
        method: :get,
        status: 200,
        pid: self(),
        monotonic_time: System.monotonic_time(),
        req_headers: [{"x-api-key", "secret"}, {"accept", "application/json"}],
        resp_headers: [{"authorization", "Bearer token"}]
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_headers == [
               {"x-api-key", "••••redacted••••"},
               {"accept", "application/json"}
             ]

      assert event.response_headers == [{"authorization", "••••redacted••••"}]
    end
  end

  # ── Finch handler (new format — Finch.Request struct) ──

  describe "handle_finch_event/4 — new format (Finch.Request)" do
    test "parses new Finch telemetry format with Finch.Request" do
      request = %{
        scheme: :https,
        host: "jsonplaceholder.typicode.com",
        port: 443,
        method: "GET",
        path: "/posts/1",
        headers: [{"accept", "application/json"}],
        body: nil,
        query: nil,
        unix_socket: nil,
        private: %{}
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result: {:ok, %{status: 200, body: "[]", headers: [{"content-type", "application/json"}]}}
      }

      measurements = %{duration: 2_500_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :finch
      assert event.direction == :outbound
      assert event.method == "GET"
      assert event.host == "jsonplaceholder.typicode.com"
      assert event.path == "/posts/:id"
      assert event.full_url =~ "/posts/1"
      assert event.status == 200
      assert event.status_class == :success
      assert event.request_headers == [{"accept", "application/json"}]
    end

    test "handles new Finch format with monotonic_time in measurements" do
      request = %{
        scheme: :https,
        host: "httpbin.org",
        port: 443,
        method: "POST",
        path: "/anything",
        headers: [],
        body: ~S({"key":"value"}),
        query: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result: {:ok, %{status: 201, body: "{}", headers: []}}
      }

      measurements = %{duration: 500_000, monotonic_time: System.monotonic_time()}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.method == "POST"
      assert event.status == 201
      assert event.status_class == :success
      assert is_integer(event.timestamp)
    end

    test "captures request/response headers and bodies from Finch structs when enabled" do
      Application.put_env(:monitorex, :store_request_body, true)
      Application.put_env(:monitorex, :store_response_body, true)

      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "POST",
        path: "/orders",
        headers: [{"content-type", "application/json"}, {"authorization", "Bearer s3cr3t"}],
        body: ~S({"order_id": "abc"}),
        query: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result:
          {:ok,
           %{
             status: 201,
             body: ~S({"created": true}),
             headers: [{"content-type", "application/json"}, {"x-request-id", "req-1"}]
           }}
      }

      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_headers == [
               {"content-type", "application/json"},
               {"authorization", "••••redacted••••"}
             ]

      assert event.response_headers == [
               {"content-type", "application/json"},
               {"x-request-id", "req-1"}
             ]

      assert event.request_body == ~S({"order_id": "abc"})
      assert event.response_body == ~S({"created": true})

      Application.delete_env(:monitorex, :store_request_body)
      Application.delete_env(:monitorex, :store_response_body)
    end

    test "handles the Req-adapter Finch response tuple with iodata bodies" do
      Application.put_env(:monitorex, :store_request_body, true)
      Application.put_env(:monitorex, :store_response_body, true)

      request = %{
        scheme: :http,
        host: "localhost",
        port: 4000,
        method: "POST",
        path: "/echo/orders",
        headers: [{"content-type", "application/json"}],
        body: [~S({"order_id": "), "abc", ~S("})],
        query: nil
      }

      metadata = %{
        name: Req.Finch,
        request: request,
        result:
          {:ok,
           {%{method: :post, url: URI.parse("http://localhost:4000/echo/orders")},
            {201,
             [{"content-type", "application/json; charset=utf-8"}, {"x-request-id", "req-9"}],
             [~S({"ok":true,"order_id":"), "abc", ~S("})], []}}}
      }

      measurements = %{duration: 2_000_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.status == 201
      assert event.status_class == :success

      assert event.response_headers == [
               {"content-type", "application/json; charset=utf-8"},
               {"x-request-id", "req-9"}
             ]

      assert event.request_body == ~S({"order_id": "abc"})
      assert event.response_body == ~S({"ok":true,"order_id":"abc"})

      Application.delete_env(:monitorex, :store_request_body)
      Application.delete_env(:monitorex, :store_response_body)
    end

    test "handles the flat Req-adapter Finch response tuple" do
      Application.put_env(:monitorex, :store_request_body, true)
      Application.put_env(:monitorex, :store_response_body, true)

      request = %{
        scheme: :http,
        host: "localhost",
        port: 4000,
        method: "GET",
        path: "/echo/users",
        headers: [{"accept", "application/json"}],
        body: nil,
        query: nil
      }

      metadata = %{
        name: Req.Finch,
        request: request,
        result:
          {:ok,
           {200, [{"content-type", "application/json"}, {"x-request-id", "req-flat"}],
            [~S({"ok":true})], []}}
      }

      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.status == 200

      assert event.response_headers == [
               {"content-type", "application/json"},
               {"x-request-id", "req-flat"}
             ]

      assert event.response_body == ~S({"ok":true})

      Application.delete_env(:monitorex, :store_request_body)
      Application.delete_env(:monitorex, :store_response_body)
    end

    test "captures bodies for slow requests from Finch structs even without body storage" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, 1)

      request = %{
        scheme: :http,
        host: "localhost",
        port: 4000,
        method: "POST",
        path: "/echo/slow",
        headers: [],
        body: [~S({"slow":), "true", ~S(})],
        query: nil
      }

      metadata = %{
        name: Req.Finch,
        request: request,
        result: {:ok, {200, [{"content-type", "application/json"}], [~S({"slow":true})], []}}
      }

      measurements = %{duration: 5_000_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.slow == true
      assert event.request_body == ~S({"slow":true})
      assert event.response_body == ~S({"slow":true})

      Application.delete_env(:monitorex, :slow_request_threshold_ms)
    end

    test "handles new Finch format exception event" do
      request = %{
        scheme: :https,
        host: "bad.example.com",
        port: 443,
        method: "GET",
        path: "/fail",
        headers: [],
        body: nil,
        query: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result: {:error, :timeout}
      }

      measurements = %{duration: 10_000_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :exception],
          measurements,
          metadata,
          []
        )

      assert event.source == :finch
      assert event.direction == :outbound
      assert event.status == nil
      assert event.status_class == :server_error
      assert event.error != nil
    end

    test "new format with query string builds full URL" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/search",
        headers: [],
        body: nil,
        query: "q=hello&page=1"
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result: {:ok, %{status: 200, body: "[]", headers: []}}
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          metadata,
          []
        )

      assert event.full_url =~ "q=hello"
      assert event.full_url =~ "page=1"
    end

    test "extracts status and headers from a Req streaming accumulator" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/stream",
        headers: [],
        body: nil,
        query: nil
      }

      response = %{
        status: 503,
        headers: [{"content-type", "text/plain"}],
        body: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result: {:ok, {%{method: "GET"}, response}}
      }

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          %{duration: 1_000_000},
          metadata,
          []
        )

      assert event.status == 503
      assert event.status_class == :server_error
      assert event.response_headers == [{"content-type", "text/plain"}]
    end

    test "classifies a Finch connection error in a stop event as an error" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/fail",
        headers: [],
        body: nil,
        query: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        result: {:error, %{reason: :econnrefused}, {%{}, {nil, [], [], []}}}
      }

      event =
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          %{duration: 1_000_000},
          metadata,
          []
        )

      assert event.status == nil
      assert event.status_class == :server_error
      assert event.error =~ "econnrefused"
    end

    test "captures async HTTP/1 Finch recv events" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/async",
        headers: [],
        body: nil,
        query: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        status: 200,
        headers: [{"x-test", "1"}]
      }

      event =
        EventHandler.handle_finch_recv_event(
          [:finch, :recv, :stop],
          %{duration: 2_000_000, idle_time: 0},
          metadata,
          []
        )

      assert event.source == :finch
      assert event.status == 200
      assert event.status_class == :success
      assert event.response_headers == [{"x-test", "1"}]
    end

    test "captures async Finch recv exceptions" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/async-exception",
        headers: [],
        body: nil,
        query: nil
      }

      metadata = %{name: :test_pool, request: request, reason: :timeout}

      event =
        EventHandler.handle_finch_recv_event(
          [:finch, :recv, :exception],
          %{duration: 1_000_000},
          metadata,
          []
        )

      assert event.status == nil
      assert event.status_class == :server_error
      assert event.error =~ "timeout"
    end

    test "captures async HTTP/1 errored stops with no status" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/async-error",
        headers: [],
        body: nil,
        query: nil
      }

      metadata = %{
        name: :test_pool,
        request: request,
        status: nil,
        error: %{reason: :closed}
      }

      event =
        EventHandler.handle_finch_recv_event(
          [:finch, :recv, :stop],
          %{duration: 1_000_000, idle_time: 0},
          metadata,
          []
        )

      assert event.status == nil
      assert event.status_class == :server_error
      assert event.error =~ "closed"
    end

    test "uses the earliest async phase for the reported duration" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/async-duration",
        headers: [],
        body: nil,
        query: nil
      }

      EventHandler.handle_finch_phase_event(
        [:finch, :queue, :start],
        %{},
        %{request: request},
        []
      )

      Process.sleep(20)

      event =
        EventHandler.handle_finch_recv_event(
          [:finch, :recv, :stop],
          %{duration: 1_000, idle_time: 0},
          %{name: :test_pool, request: request, status: 200, headers: []},
          []
        )

      assert event.duration_ms >= 10
    end

    test "does not double-count synchronous HTTP/1 recv events" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/sync",
        headers: [],
        body: nil,
        query: nil
      }

      EventHandler.handle_finch_start_event([:finch, :request, :start], %{}, %{}, [])

      metadata = %{
        name: :test_pool,
        request: request,
        status: 200,
        headers: []
      }

      assert EventHandler.handle_finch_recv_event(
               [:finch, :recv, :stop],
               %{duration: 1_000_000, idle_time: 0},
               metadata,
               []
             ) == nil

      EventHandler.handle_finch_event(
        [:finch, :request, :stop],
        %{duration: 1_000_000},
        %{name: :test_pool, request: request, result: {:ok, %{status: 200, headers: []}}},
        []
      )
    end

    test "ignores synchronous HTTP/2 receive stops" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/http2",
        headers: [],
        body: nil,
        query: nil
      }

      assert EventHandler.handle_finch_recv_event(
               [:finch, :recv, :stop],
               %{duration: 1_000_000},
               %{name: :test_pool, request: request, status: 200, headers: []},
               []
             ) == nil
    end

    test "does not double-count synchronous recv exceptions" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/sync-exception",
        headers: [],
        body: nil,
        query: nil
      }

      EventHandler.handle_finch_start_event([:finch, :request, :start], %{}, %{}, [])

      assert EventHandler.handle_finch_recv_event(
               [:finch, :recv, :exception],
               %{duration: 1_000_000},
               %{name: :test_pool, request: request, reason: :timeout},
               []
             ) == nil

      EventHandler.handle_finch_event(
        [:finch, :request, :exception],
        %{duration: 1_000_000},
        %{name: :test_pool, request: request, reason: :timeout},
        []
      )
    end

    test "ignores recv events without an HTTP/1 response status" do
      request = %{
        scheme: :https,
        host: "api.example.com",
        port: 443,
        method: "GET",
        path: "/http2",
        headers: [],
        body: nil,
        query: nil
      }

      assert EventHandler.handle_finch_recv_event(
               [:finch, :recv, :stop],
               %{duration: 1_000_000, idle_time: 0},
               %{name: :test_pool, request: request, status: nil},
               []
             ) == nil
    end
  end

  # ── Req handler ──

  describe "handle_req_event/4" do
    test "parses Req telemetry [:req, :request, :pipeline, :stop] into Event" do
      url = URI.parse("https://api.example.com/api/v1/data")
      mono = System.monotonic_time()

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        resp_headers: %{"content-type" => ["application/json"]},
        monotonic_time: mono
      }

      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :req
      assert event.direction == :outbound
      assert event.method == "GET"
      assert event.host == "api.example.com"
      assert event.path == "/api/v1/data"
      assert String.contains?(event.full_url, "/api/v1/data")
      assert event.status == 200
      assert event.status_class == :success
      assert is_float(event.duration_ms)
      assert_in_delta event.duration_ms, 1.0, 0.01
    end

    test "handles Req error status codes" do
      url = URI.parse("https://api.example.com/error")
      metadata = %{url: url, method: :post, status: 500, resp_headers: %{}}
      measurements = %{duration: 500_000}

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          measurements,
          metadata,
          []
        )

      assert event.status == 500
      assert event.status_class == :server_error
      assert event.method == "POST"
    end

    test "parses Req exception event" do
      url = URI.parse("https://api.example.com/timeout")

      metadata = %{
        url: url,
        method: :get,
        headers: [],
        error: %RuntimeError{message: "connection timeout"}
      }

      measurements = %{duration: 10_000_000}

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :error],
          measurements,
          metadata,
          []
        )

      assert event.source == :req
      assert event.direction == :outbound
      assert event.method == "GET"
      assert event.host == "api.example.com"
      assert event.path == "/timeout"
      assert event.status == nil
      assert event.status_class == :server_error
      assert event.error != nil
    end

    test "redacts sensitive query parameters in Req events" do
      url = URI.parse("https://api.example.com/auth?token=s3cr3t&page=1")
      metadata = %{url: url, method: :post, status: 200, resp_headers: %{}}
      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          measurements,
          metadata,
          []
        )

      assert String.contains?(event.full_url, "page=1")

      assert String.contains?(event.full_url, "token=%5BREDACTED%5D") or
               String.contains?(event.full_url, "token=[REDACTED]")
    end

    test "redacts response headers in Req events" do
      url = URI.parse("https://api.example.com/data")

      metadata = %{
        url: url,
        method: :get,
        status: 200,
        resp_headers: %{
          "authorization" => ["Bearer token"],
          "content-type" => ["application/json"]
        }
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          measurements,
          metadata,
          []
        )

      assert event.response_headers == [
               {"authorization", "••••redacted••••"},
               {"content-type", "application/json"}
             ]
    end

    test "catch-all returns nil for unexpected Req events" do
      assert EventHandler.handle_req_event([:req, :start], %{}, %{}, []) == nil
    end

    test "handles string URL in Req request" do
      metadata = %{
        url: "https://str.example.com/path",
        method: :get,
        status: 200,
        resp_headers: %{}
      }

      measurements = %{duration: 100_000}

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :req
      assert event.host == "str.example.com"
      assert event.path == "/path"
      assert event.status == 200
    end
  end

  # ── Phoenix handler ──

  describe "handle_phoenix_event/4" do
    test "parses Phoenix telemetry into Event" do
      base_conn = Test.conn(:get, "/api/v1/users", nil)

      conn =
        base_conn
        |> Map.put(:status, 200)
        |> Map.put(:host, "example.com")

      mono = System.monotonic_time()

      metadata = %{
        conn: conn,
        monotonic_time: mono
      }

      measurements = %{duration: 3_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event.source == :phoenix
      assert event.direction == :inbound
      assert event.method == "GET"
      assert event.host == "example.com"
      assert event.path == "/api/v1/users"
      assert event.status == 200
      assert event.status_class == :success
      assert is_float(event.duration_ms)
      assert_in_delta event.duration_ms, 3.0, 0.01
      assert event.consumer == nil
    end

    test "accepts path when inbound_path_prefixes matches" do
      Application.put_env(:monitorex, :inbound_path_prefixes, ["/api"])

      base_conn = Test.conn(:get, "/api/v1/products", nil)

      conn =
        base_conn
        |> Map.put(:status, 200)
        |> Map.put(:host, "example.com")

      metadata = %{conn: conn}
      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event != nil
      assert event.path == "/api/v1/products"

      Application.delete_env(:monitorex, :inbound_path_prefixes)
    end

    test "filters path when inbound_path_prefixes does not match" do
      Application.put_env(:monitorex, :inbound_path_prefixes, ["/api"])

      base_conn = Test.conn(:get, "/health", nil)

      conn =
        base_conn
        |> Map.put(:status, 200)
        |> Map.put(:host, "example.com")

      metadata = %{conn: conn}
      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event == nil

      Application.delete_env(:monitorex, :inbound_path_prefixes)
    end

    test "allows all paths when inbound_path_prefixes is not configured" do
      Application.delete_env(:monitorex, :inbound_path_prefixes)

      base_conn = Test.conn(:get, "/health", nil)

      conn =
        base_conn
        |> Map.put(:status, 200)
        |> Map.put(:host, "example.com")

      metadata = %{conn: conn}
      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event != nil
      assert event.path == "/health"
    end

    test "extracts consumer from conn when available" do
      base_conn = Test.conn(:get, "/api/v1/orders", nil)

      conn =
        base_conn
        |> Map.put(:status, 200)
        |> Map.put(:host, "example.com")
        |> Map.put(:req_headers, [{"authorization", "Basic " <> Base.encode64("alice:pass")}])

      metadata = %{conn: conn}
      measurements = %{duration: 2_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event != nil
      assert event.consumer == "alice"
    end

    test "redacts request and response headers from conn" do
      base_conn = Test.conn(:get, "/api/v1/orders", nil)

      conn =
        base_conn
        |> Map.put(:status, 200)
        |> Map.put(:host, "example.com")
        |> Map.put(:req_headers, [
          {"authorization", "Bearer secret"},
          {"accept", "application/json"}
        ])
        |> Map.put(:resp_headers, [
          {"set-cookie", "session=abc"},
          {"content-type", "application/json"}
        ])

      metadata = %{conn: conn}
      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_headers == [
               {"authorization", "••••redacted••••"},
               {"accept", "application/json"}
             ]

      assert event.response_headers == [
               {"set-cookie", "••••redacted••••"},
               {"content-type", "application/json"}
             ]
    end

    test "stores request and response bodies from metadata when enabled" do
      Application.put_env(:monitorex, :store_request_body, true)
      Application.put_env(:monitorex, :store_response_body, true)

      base_conn = Test.conn(:post, "/api/v1/orders", nil)

      conn =
        base_conn
        |> Map.put(:status, 201)
        |> Map.put(:host, "example.com")

      metadata = %{conn: conn, request_body: ~S({"id":1}), response_body: ~S({"ok":true})}
      measurements = %{duration: 1_000_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event.request_body == ~S({"id":1})
      assert event.response_body == ~S({"ok":true})

      Application.delete_env(:monitorex, :store_request_body)
      Application.delete_env(:monitorex, :store_response_body)
    end

    test "handles error status codes in Phoenix events" do
      base_conn = Test.conn(:get, "/api/v1/items", nil)

      conn =
        base_conn
        |> Map.put(:status, 500)
        |> Map.put(:host, "example.com")

      metadata = %{conn: conn}
      measurements = %{duration: 500_000}

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          measurements,
          metadata,
          []
        )

      assert event.status == 500
      assert event.status_class == :server_error
    end
  end

  # ── Slow request tracing ──

  describe "tag_slow_request/2" do
    test "tags event as slow when duration exceeds threshold" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, 100)
      on_exit(fn -> Application.delete_env(:monitorex, :slow_request_threshold_ms) end)

      event = %Event{
        source: :tesla,
        direction: :outbound,
        method: "GET",
        host: "a.com",
        path: "/x",
        status: 200,
        status_class: :success,
        duration_ms: 150.0
      }

      tagged = EventHandler.tag_slow_request(event, %{request_body: "req", response_body: "resp"})

      assert tagged.slow == true
      assert tagged.request_body == "req"
      assert tagged.response_body == "resp"
    end

    test "does not tag event as slow when under threshold" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, 100)
      on_exit(fn -> Application.delete_env(:monitorex, :slow_request_threshold_ms) end)

      event = %Event{
        source: :tesla,
        direction: :outbound,
        method: "GET",
        host: "a.com",
        path: "/x",
        status: 200,
        status_class: :success,
        duration_ms: 50.0
      }

      tagged = EventHandler.tag_slow_request(event, %{request_body: "req", response_body: "resp"})

      assert tagged.slow == false
      assert tagged.request_body == nil
      assert tagged.response_body == nil
    end

    test "disabled when threshold is nil" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, nil)
      on_exit(fn -> Application.delete_env(:monitorex, :slow_request_threshold_ms) end)

      event = %Event{
        source: :tesla,
        direction: :outbound,
        method: "GET",
        host: "a.com",
        path: "/x",
        status: 200,
        status_class: :success,
        duration_ms: 500.0
      }

      tagged = EventHandler.tag_slow_request(event, %{request_body: "req", response_body: "resp"})

      assert tagged.slow == false
    end

    test "disabled when threshold is zero" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, 0)
      on_exit(fn -> Application.delete_env(:monitorex, :slow_request_threshold_ms) end)

      event = %Event{
        source: :tesla,
        direction: :outbound,
        method: "GET",
        host: "a.com",
        path: "/x",
        status: 200,
        status_class: :success,
        duration_ms: 500.0
      }

      tagged = EventHandler.tag_slow_request(event, %{request_body: "req", response_body: "resp"})

      assert tagged.slow == false
    end

    test "handles nil event" do
      assert EventHandler.tag_slow_request(nil, %{}) == nil
    end

    test "handles non-map metadata" do
      event = %Event{
        source: :tesla,
        direction: :outbound,
        method: "GET",
        host: "a.com",
        path: "/x",
        status: 200,
        status_class: :success,
        duration_ms: 150.0
      }

      Application.put_env(:monitorex, :slow_request_threshold_ms, 100)
      on_exit(fn -> Application.delete_env(:monitorex, :slow_request_threshold_ms) end)
      tagged = EventHandler.tag_slow_request(event, "bad")
      assert tagged.slow == true
    end

    test "truncates slow request bodies to max_body_bytes" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, 100)
      Application.put_env(:monitorex, :max_body_bytes, 10)

      on_exit(fn ->
        Application.delete_env(:monitorex, :slow_request_threshold_ms)
        Application.delete_env(:monitorex, :max_body_bytes)
      end)

      event = %Event{
        source: :tesla,
        direction: :outbound,
        method: "GET",
        host: "a.com",
        path: "/x",
        status: 200,
        status_class: :success,
        duration_ms: 150.0
      }

      large_body = String.duplicate("a", 100)

      tagged =
        EventHandler.tag_slow_request(event, %{
          request_body: large_body,
          response_body: large_body
        })

      assert String.ends_with?(tagged.request_body, "\n[truncated]")
      assert byte_size(tagged.request_body) < byte_size(large_body)
      assert String.ends_with?(tagged.response_body, "\n[truncated]")
    end

    test "env cleanup after slow_request tests" do
      Application.put_env(:monitorex, :slow_request_threshold_ms, 50)
      on_exit(fn -> Application.delete_env(:monitorex, :slow_request_threshold_ms) end)
      assert Application.get_env(:monitorex, :slow_request_threshold_ms) == 50
    end
  end

  describe "credentials in URLs of headers" do
    @location "http://user:s3cret@api.example.com/next?token=t0ken&page=1"
    @redacted "http://api.example.com/next?token=[REDACTED]&page=1"

    test "are not stored for outbound requests" do
      headers = [{"location", @location}, {"content-type", "text/plain; charset=utf-8"}]
      measurements = %{duration: 1_000}
      tesla = %{url: "http://api.example.com/a", method: :get, status: 302, headers: headers}

      request = %{
        method: "GET",
        scheme: :http,
        host: "api.example.com",
        port: 80,
        path: "/a",
        query: nil,
        headers: [{"referer", @location}],
        body: nil
      }

      events = [
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          %{env: tesla},
          []
        ),
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          %{request: request, result: {:ok, %{status: 302, headers: headers, body: ""}}},
          []
        ),
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          measurements,
          %{
            url: URI.parse("http://api.example.com/a"),
            method: :get,
            status: 302,
            resp_headers: %{"location" => [@location]}
          },
          []
        )
      ]

      for event <- events do
        assert {"location", @redacted} in event.response_headers
        refute inspect(event) =~ "s3cret"
        refute inspect(event) =~ "t0ken"
      end

      assert {"content-type", "text/plain; charset=utf-8"} in hd(events).response_headers
    end

    test "are not stored for inbound requests" do
      conn =
        %Plug.Conn{
          method: "GET",
          request_path: "/reset",
          status: 302,
          req_headers: [{"referer", @location}],
          resp_headers: [{"location", "/reset?token=t0ken"}]
        }

      event =
        EventHandler.handle_phoenix_event(
          [:phoenix, :router_dispatch, :stop],
          %{duration: 1_000},
          %{conn: conn},
          []
        )

      assert {"referer", @redacted} in event.request_headers
      assert {"location", "/reset?token=[REDACTED]"} in event.response_headers
    end
  end

  describe "credentials in outbound URLs" do
    @url "http://user:s3cret@api.example.com/v1/items?API_KEY=abcdef"

    test "are not stored for successful requests" do
      for metadata <- [
            %{env: %{url: @url, method: :get, status: 200, headers: []}},
            %{url: URI.parse(@url), method: :get, status: 200}
          ] do
        event =
          EventHandler.handle_tesla_event(
            [:tesla, :request, :stop],
            %{duration: 1_000},
            metadata,
            []
          )

        assert event.host == "api.example.com"
        refute inspect(event) =~ "s3cret"
        refute inspect(event) =~ "abcdef"
      end

      event =
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :stop],
          %{duration: 1_000},
          %{url: URI.parse(@url), method: :get, status: 200},
          []
        )

      refute inspect(event) =~ "s3cret"
    end

    test "are not stored when the scheme was forgotten" do
      # The client refuses this URL, and the event would hold the password as a path
      url = "user:s3cret@api.example.com/v1/items"
      reason = %ArgumentError{message: "invalid scheme \"user\" for url: #{url}"}
      measurements = %{duration: 1_000}

      events = [
        EventHandler.handle_tesla_event(
          [:tesla, :request, :exception],
          measurements,
          %{env: %{url: url, method: :get, headers: []}, reason: reason},
          []
        ),
        EventHandler.handle_tesla_event(
          [:tesla, :request, :stop],
          measurements,
          %{url: url, method: :get, status: nil},
          []
        ),
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :error],
          measurements,
          %{url: URI.parse(url), method: :get, error: reason},
          []
        )
      ]

      for event <- events, do: refute(inspect(event) =~ "s3cret")
    end

    test "are not stored with an error" do
      reason = %ArgumentError{message: "invalid scheme for url: #{@url}"}
      measurements = %{duration: 1_000}
      env = %{url: @url, method: :get, headers: []}

      request = %{
        method: "GET",
        scheme: :http,
        host: "api.example.com",
        port: 80,
        path: "/v1/items",
        query: nil,
        headers: [],
        body: nil
      }

      events = [
        EventHandler.handle_tesla_event(
          [:tesla, :request, :exception],
          measurements,
          %{env: env, reason: reason},
          []
        ),
        EventHandler.handle_finch_event(
          [:finch, :request, :stop],
          measurements,
          %{request: request, result: {:error, reason}},
          []
        ),
        EventHandler.handle_finch_event(
          [:finch, :request, :exception],
          measurements,
          %{request: request, reason: reason},
          []
        ),
        EventHandler.handle_finch_recv_event(
          [:finch, :recv, :exception],
          measurements,
          %{request: request, reason: reason},
          []
        ),
        EventHandler.handle_req_event(
          [:req, :request, :pipeline, :error],
          measurements,
          %{url: URI.parse(@url), method: :get, error: reason},
          []
        )
      ]

      for event <- events do
        assert event.error =~ "invalid scheme for url: http://api.example.com/v1/items"
        refute inspect(event) =~ "s3cret"
      end
    end
  end
end
