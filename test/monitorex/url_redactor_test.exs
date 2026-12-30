defmodule Monitorex.URLRedactorTest do
  # These tests mutate the global :sensitive_query_params application env.
  use ExUnit.Case, async: false

  alias Monitorex.URLRedactor

  describe "default denylist" do
    test "redacts 'key' parameter" do
      assert URLRedactor.redact("https://api.stripe.com/v1/charges?key=sk_live_xxx") ==
               "https://api.stripe.com/v1/charges?key=%5BREDACTED%5D"
    end

    test "redacts 'token' parameter" do
      assert URLRedactor.redact("https://api.example.com/data?token=abc123def456") ==
               "https://api.example.com/data?token=%5BREDACTED%5D"
    end

    test "redacts 'api_key' parameter" do
      assert URLRedactor.redact("https://api.example.com/v1?api_key=my-secret-key") ==
               "https://api.example.com/v1?api_key=%5BREDACTED%5D"
    end

    test "redacts 'apikey' parameter" do
      assert URLRedactor.redact("https://api.example.com/v1?apikey=abc123") ==
               "https://api.example.com/v1?apikey=%5BREDACTED%5D"
    end

    test "redacts 'secret' parameter" do
      assert URLRedactor.redact("https://api.example.com/v1?secret=sup3rs3cr3t") ==
               "https://api.example.com/v1?secret=%5BREDACTED%5D"
    end

    test "redacts 'password' parameter" do
      assert URLRedactor.redact("https://api.example.com/login?password=hunter2") ==
               "https://api.example.com/login?password=%5BREDACTED%5D"
    end

    test "redacts 'auth' parameter" do
      assert URLRedactor.redact("https://api.example.com/v1?auth=bearer_token") ==
               "https://api.example.com/v1?auth=%5BREDACTED%5D"
    end

    test "redacts 'access_token' parameter" do
      assert URLRedactor.redact("https://api.example.com/v1?access_token=ghp_xxxxx") ==
               "https://api.example.com/v1?access_token=%5BREDACTED%5D"
    end

    test "redacts 'refresh_token' parameter" do
      assert URLRedactor.redact("https://api.example.com/v1?refresh_token=rt_xxxxx") ==
               "https://api.example.com/v1?refresh_token=%5BREDACTED%5D"
    end
  end

  describe "non-sensitive parameters" do
    test "preserves non-sensitive params" do
      assert URLRedactor.redact("https://api.example.com/users?page=1&per_page=20&sort=name") ==
               "https://api.example.com/users?page=1&per_page=20&sort=name"
    end

    test "redacts only sensitive params, preserves others" do
      assert URLRedactor.redact(
               "https://api.example.com/v1?key=secret&page=1&token=abc&sort=desc"
             ) ==
               "https://api.example.com/v1?key=%5BREDACTED%5D&page=1&token=%5BREDACTED%5D&sort=desc"
    end
  end

  describe "edge cases" do
    test "handles URLs with no query string" do
      assert URLRedactor.redact("https://api.example.com/health") ==
               "https://api.example.com/health"
    end

    test "handles nil" do
      assert URLRedactor.redact(nil) == nil
    end

    test "handles empty string" do
      assert URLRedactor.redact("") == ""
    end

    test "handles empty query string" do
      assert URLRedactor.redact("https://api.example.com/health?") ==
               "https://api.example.com/health?"
    end

    test "matches param names in any case and keeps them as written" do
      assert URLRedactor.redact("https://api.example.com?Key=value&API_KEY=value&Page=1") ==
               "https://api.example.com?Key=%5BREDACTED%5D&API_KEY=%5BREDACTED%5D&Page=1"
    end
  end

  describe "user info" do
    test "is removed with and without a query string" do
      assert URLRedactor.redact("http://user:s3cret@api.example.com:8080/v1") ==
               "http://api.example.com:8080/v1"

      assert URLRedactor.redact("http://user:s3cret@api.example.com/v1?page=1&key=abc") ==
               "http://api.example.com/v1?page=1&key=%5BREDACTED%5D"
    end

    test "is removed when it is only a token or contains an at sign" do
      assert URLRedactor.redact("https://ghp_token@api.example.com") == "https://api.example.com"

      assert URLRedactor.redact("https://a@b:c@d@api.example.com/x") ==
               "https://api.example.com/x"
    end

    test "is removed when the URL has no host or no scheme" do
      assert URLRedactor.redact("http://user:s3cret@/v1") == "http:///v1"
      assert URLRedactor.redact("//user:s3cret@api.example.com/v1") == "//api.example.com/v1"
    end

    test "is removed when the scheme was forgotten" do
      assert URLRedactor.redact("user:s3cret@api.example.com/v1") == "api.example.com/v1"
    end

    test "is not confused with an at sign after the host" do
      for url <- ["https://api.example.com/@user/x", "https://api.example.com/x?mail=a@b.c#d@e"] do
        assert URI.parse(URLRedactor.redact(url)).host == "api.example.com"
      end

      assert URLRedactor.redact("https://api.example.com/@user/x") ==
               "https://api.example.com/@user/x"
    end
  end

  describe "fragment" do
    test "is redacted like the query string" do
      assert URLRedactor.redact("https://api.example.com/cb#access_token=abc&state=1") ==
               "https://api.example.com/cb#access_token=[REDACTED]&state=1"

      assert URLRedactor.redact("https://api.example.com/cb?page=1#Token=abc") ==
               "https://api.example.com/cb?page=1#Token=[REDACTED]"

      assert URLRedactor.redact("https://api.example.com/docs#key-concepts") ==
               "https://api.example.com/docs#key-concepts"
    end
  end

  describe "redact_text/1" do
    test "removes the user info of a URL whose scheme was forgotten" do
      # The message of Finch for such a URL
      assert URLRedactor.redact_text(
               ~S(invalid scheme \"user\" for url: user:s3cret@api.example.com/x?token=abc)
             ) == ~S(invalid scheme \"user\" for url: api.example.com/x?token=[REDACTED])
    end

    test "removes the user info of an inspected URI" do
      text = inspect({:bad_uri, URI.parse("http://user:s3cret@api.example.com/x?token=abc")})
      assert text =~ "s3cret"
      redacted = URLRedactor.redact_text(text)
      refute redacted =~ "s3cret"
      refute redacted =~ "abc"
      assert redacted =~ ~s(host: "api.example.com")

      nested = URLRedactor.redact_text(inspect(%RuntimeError{message: text}))
      refute nested =~ "s3cret"
    end

    test "removes a password that contains a quote" do
      message = inspect("cannot reach http://user:a\"s3cret@api.example.com/x")

      assert URLRedactor.redact_text(message) ==
               inspect("cannot reach http://api.example.com/x")
    end

    test "redacts parameters with encoded names" do
      assert URLRedactor.redact_text("/x?api%5Fkey=abc&page=1") ==
               "/x?api%5Fkey=[REDACTED]&page=1"

      assert URLRedactor.redact_text("/x?a%zz=abc&token=abc") == "/x?a%zz=abc&token=[REDACTED]"
    end

    test "removes the user info of every URL in a text" do
      assert URLRedactor.redact_text(
               ~s(no scheme in "http://user:s3cret@a.example/x", tried https://t0ken@b.example.)
             ) == ~s(no scheme in "http://a.example/x", tried https://b.example.)
    end

    test "keeps other text, such as addresses" do
      for text <- [
            "mail ops@example.com about https://api.example.com/@user",
            "{:nodedown, :app@host}",
            ~s("Not?A_Brand";v="24", "Chromium";v="140")
          ] do
        assert URLRedactor.redact_text(text) == text
      end
    end
  end

  describe "custom config" do
    setup do
      Application.put_env(:monitorex, :sensitive_query_params, ["custom_secret"])
      on_exit(fn -> Application.delete_env(:monitorex, :sensitive_query_params) end)
    end

    test "respects custom sensitive param names from config" do
      assert URLRedactor.redact("https://api.example.com/v1?custom_secret=xxx&page=1") ==
               "https://api.example.com/v1?custom_secret=%5BREDACTED%5D&page=1"
    end

    test "matches custom names in any case" do
      Application.put_env(:monitorex, :sensitive_query_params, ["X-Signature"])

      assert URLRedactor.redact("https://api.example.com/v1?x-signature=a&X-SIGNATURE=b") ==
               "https://api.example.com/v1?x-signature=%5BREDACTED%5D&X-SIGNATURE=%5BREDACTED%5D"
    end

    test "accepts names that are atoms" do
      Application.put_env(:monitorex, :sensitive_query_params, [:signature])

      assert URLRedactor.redact("https://api.example.com/v1?signature=a") ==
               "https://api.example.com/v1?signature=%5BREDACTED%5D"

      assert URLRedactor.redact_text("/v1?signature=a") == "/v1?signature=[REDACTED]"
    end

    test "does not use defaults when custom config is set" do
      assert URLRedactor.redact("https://api.example.com/v1?key=should_not_be_redacted") ==
               "https://api.example.com/v1?key=should_not_be_redacted"
    end
  end
end
