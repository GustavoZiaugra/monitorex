defmodule Monitorex.URLRedactor do
  @moduledoc """
  Redacts credentials from URLs to prevent accidental leakage of tokens, keys,
  and passwords in stored/displayed outbound URLs.

  Before a URL is written to storage, the values of sensitive query parameters
  are replaced with `[REDACTED]`, also in the fragment, and the user info
  (`user:password@`) is removed. Parameter names match in any case.
  """

  @default_sensitive ~w(key token api_key apikey secret password auth access_token refresh_token)

  # The authority of a URL ends at the first "/", "?" or "#", and its user info at
  # the last "@" before that. The scheme may have been forgotten.
  @user_info ~r{^((?:[a-z][a-z0-9+.\-]*:)?//)?[^/?#]*@}i

  # In a text, which may be the result of `inspect/1`: quotes end a URL unless they
  # are escaped. Clients choose the text of headers, so no pattern may scan the same
  # part again from every position.
  @user_info_in_text [
    ~r'\b([a-z][a-z0-9+.\-]{0,30}://)(?:\\.|[^/?#\s"\\])*@'i,
    # The fields of a `URI`
    ~r{(\bauthority: \\*")[^"\\]*@},
    ~r{(\buserinfo: \\*")[^"\\]*},
    # "user:password@host" without a scheme
    ~r{(?<![^\s"])(?<!\\")()[^\s/?#"\\:]+:(?:\\.|[^\s/?#"\\])+@}
  ]
  @param_in_text ~r{([?&#"])([^?&#=\s"\\]+)=[^&#\s"\\<>]*}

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
    url = @user_info |> Regex.replace(url, "\\1") |> redact_fragment()
    uri = URI.parse(url)

    if is_nil(uri.query) or uri.query == "" do
      url
    else
      names = sensitive_names()

      params =
        uri.query
        |> URI.query_decoder()
        |> Enum.to_list()

      redacted =
        Enum.map(params, fn {key, value} ->
          if String.downcase(key) in names, do: {key, "[REDACTED]"}, else: {key, value}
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
    @user_info_in_text
    |> Enum.reduce(text, &Regex.replace(&1, &2, "\\1"))
    |> redact_params()
  end

  defp redact_fragment(url) do
    case String.split(url, "#", parts: 2) do
      [base, fragment] -> base <> redact_params("#" <> fragment)
      [_no_fragment] -> url
    end
  end

  defp redact_params(text) do
    names = sensitive_names()

    Regex.replace(@param_in_text, text, fn param, delimiter, name ->
      if name |> decode() |> String.downcase() |> Kernel.in(names),
        do: "#{delimiter}#{name}=[REDACTED]",
        else: param
    end)
  end

  defp decode(name) do
    URI.decode_www_form(name)
  rescue
    # Not percent-encoded correctly
    ArgumentError -> name
  end

  defp sensitive_names do
    :monitorex
    |> Application.get_env(:sensitive_query_params, @default_sensitive)
    |> Enum.map(&(&1 |> to_string() |> String.downcase()))
  end
end
