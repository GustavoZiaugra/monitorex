defmodule Monitorex.ConsumerIdentifierTest do
  use ExUnit.Case, async: true

  alias Monitorex.ConsumerIdentifier
  alias Plug.Conn
  alias Plug.Test

  defp conn(headers) do
    Map.put(Test.conn(:get, "/", nil), :req_headers, headers)
  end

  describe "basic-auth username" do
    test "extracts username from valid basic auth" do
      c = conn([{"authorization", "Basic " <> Base.encode64("alice:secret123")}])
      assert ConsumerIdentifier.identify(c) == "alice"
    end

    test "handles username with colons in password" do
      c = conn([{"authorization", "Basic " <> Base.encode64("bob:pass:word:with:colons")}])
      assert ConsumerIdentifier.identify(c) == "bob"
    end

    test "returns nil when basic auth has no username" do
      c = conn([{"authorization", "Basic " <> Base.encode64(":onlypassword")}])
      assert ConsumerIdentifier.identify(c) == nil
    end

    test "returns nil for missing authorization header" do
      c = conn([])
      assert ConsumerIdentifier.identify(c) == nil
    end

    test "returns nil for non-basic auth scheme" do
      c = conn([{"authorization", "Bearer some.token.here"}])
      assert ConsumerIdentifier.identify(c) == nil
    end

    test "returns nil for malformed base64" do
      c = conn([{"authorization", "Basic not-valid-base64!!!"}])
      assert ConsumerIdentifier.identify(c) == nil
    end
  end

  describe "x-api-key header" do
    test "extracts first 8 characters of x-api-key" do
      c = conn([{"x-api-key", "sk-abcdef123456"}])
      assert ConsumerIdentifier.identify(c) == "sk-abcde"
    end

    test "handles short api keys" do
      c = conn([{"x-api-key", "short"}])
      assert ConsumerIdentifier.identify(c) == "short"
    end

    test "returns nil when x-api-key is missing" do
      c = conn([])
      assert ConsumerIdentifier.identify(c) == nil
    end
  end

  describe "invalid UTF-8 from the client" do
    @replacement <<0xFFFD::utf8>>

    test "is replaced in the basic-auth username" do
      c = conn([{"authorization", "Basic " <> Base.encode64(<<255, 254>> <> "bob:x")}])
      assert ConsumerIdentifier.identify(c) == @replacement <> "bob"
    end

    test "is replaced in the API key" do
      c = conn([{"x-api-key", "ab" <> <<255>> <> "cd"}])
      assert ConsumerIdentifier.identify(c) == "ab" <> @replacement <> "cd"
    end
  end

  describe "priority order" do
    test "basic-auth takes priority over x-api-key" do
      c =
        conn([
          {"authorization", "Basic " <> Base.encode64("alice:pass")},
          {"x-api-key", "sk-abcdef123456"}
        ])

      assert ConsumerIdentifier.identify(c) == "alice"
    end
  end

  describe "custom consumer_fn config" do
    setup do
      Application.put_env(:monitorex, :consumer_fn, fn conn ->
        List.first(Conn.get_req_header(conn, "x-consumer"))
      end)

      on_exit(fn -> Application.delete_env(:monitorex, :consumer_fn) end)
    end

    test "custom function takes highest priority" do
      c =
        conn([
          {"x-consumer", "custom-tenant"},
          {"authorization", "Basic " <> Base.encode64("alice:pass")}
        ])

      assert ConsumerIdentifier.identify(c) == "custom-tenant"
    end

    test "invalid UTF-8 in its result is replaced" do
      assert ConsumerIdentifier.identify(conn([{"x-consumer", "a" <> <<255>>}])) ==
               "a" <> <<0xFFFD::utf8>>
    end

    test "a result that is not a string is kept" do
      Application.put_env(:monitorex, :consumer_fn, fn _conn -> :internal end)
      assert ConsumerIdentifier.identify(conn([])) == :internal
    end

    test "falls through when custom fn returns nil" do
      c = conn([{"authorization", "Basic " <> Base.encode64("alice:pass")}])
      assert ConsumerIdentifier.identify(c) == "alice"
    end
  end

  describe "nil fallback" do
    test "returns nil when no consumer info is present" do
      c = conn([])
      assert ConsumerIdentifier.identify(c) == nil
    end
  end
end
