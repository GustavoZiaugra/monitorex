defmodule Monitorex.URLRedactor do
  @moduledoc """
  Redacts credentials from URLs to prevent accidental leakage of tokens, keys,
  and passwords in stored/displayed outbound URLs.

  Before a URL is written to storage, the values of sensitive query parameters
  are replaced with `[REDACTED]` and the user info (`user:password@`) is removed.
  Parameter names match in any case.
  """

  @default_sensitive ~w(key token api_key apikey secret password auth access_token refresh_token)

  # The authority of a URL ends at the first "/", "?" or "#", and its user info at
  # the last "@" before that.
  @user_info ~r{^([a-z][a-z0-9+.\-]*:)?//[^/?#]*@}i
  @user_info_in_text ~r{\b([a-z][a-z0-9+.\-]*://)[^/?#\s"]*@}i

  @doc """
  Redacts the user info and the sensitive query parameters of the given URL.

  Uses the application config key `:sensitive_query_params` to determine
  which parameters to redact (defaults to a built-in denylist).

  ## Examples

      iex> Monitorex.URLRedactor.redact("https://api.stripe.com/v1/charges?key=sk_live_xxx")
      "https://api.stripe.com/v1/charges?key=%5BREDACTED%5D"

      iex> Monitorex.URLRedactor.redact("https://api.example.com/users/123?page=1&per_page=20")
      "https://api.example.com/users/123?page=1&per_page=20"

      iex> Monitorex.URLRedactor.redact("https://api.example.com/health")
      "https://api.example.com/health"

      iex> Monitorex.URLRedactor.redact("https://user:password@api.example.com/health")
      "https://api.example.com/health"

      iex> Monitorex.URLRedactor.redact(nil)
      nil

      iex> Monitorex.URLRedactor.redact("")
      ""

  """
  @spec redact(url :: String.t() | nil) :: String.t() | nil
  def redact(nil), do: nil
  def redact(""), do: ""

  def redact(url) when is_binary(url) do
    url = Regex.replace(@user_info, url, "\\1//")
    uri = URI.parse(url)

    if is_nil(uri.query) or uri.query == "" do
      url
    else
      sensitive_set = MapSet.new(sensitive_params(), &String.downcase/1)

      params =
        uri.query
        |> URI.query_decoder()
        |> Enum.to_list()

      redacted =
        Enum.map(params, fn {key, value} ->
          if MapSet.member?(sensitive_set, String.downcase(key)),
            do: {key, "[REDACTED]"},
            else: {key, value}
        end)

      new_query = URI.encode_query(redacted)
      URI.to_string(%{uri | query: new_query})
    end
  end

  @doc """
  Redacts the URLs inside a text, such as the message of an error.

  ## Examples

      iex> Monitorex.URLRedactor.redact_text("cannot reach http://user:password@db.example.com/?token=abc")
      "cannot reach http://db.example.com/?token=[REDACTED]"

  """
  @spec redact_text(text :: String.t()) :: String.t()
  def redact_text(text) when is_binary(text) do
    names = Enum.map_join(sensitive_params(), "|", &Regex.escape/1)
    params = Regex.compile!("([?&](?:#{names})=)[^&#\\s\"\\\\]*", "i")

    text = Regex.replace(@user_info_in_text, text, "\\1")
    Regex.replace(params, text, "\\1[REDACTED]")
  end

  defp sensitive_params do
    Application.get_env(:monitorex, :sensitive_query_params, @default_sensitive)
  end
end
