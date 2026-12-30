defmodule Monitorex.Notifiers.HTTP do
  @moduledoc false
  # Posts JSON for the notifiers. Uses hackney if the application has it, and
  # otherwise the HTTP client of Erlang/OTP, which is always there.

  require Logger

  alias Monitorex.Notifiers.TLS

  @compile {:no_warn_undefined, :hackney}

  @timeout 10_000

  @doc """
  Posts `payload` as JSON to `url`. `label` names the notifier in the log.

  The URL is not logged, because the URL of a webhook is a secret.
  """
  @spec post_json(String.t(), map(), String.t()) :: :ok | {:error, term()}
  def post_json(url, payload, label) do
    case post(url, Jason.encode!(payload)) do
      {:ok, status, _body} when status in 200..299 ->
        :ok

      {:ok, status, body} ->
        Logger.warning("#{label} notifier returned #{status}: #{inspect(body)}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.warning("#{label} notifier failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp post(url, body) do
    if Code.ensure_loaded?(:hackney), do: hackney(url, body), else: httpc(url, body)
  end

  defp hackney(url, body) do
    headers = [{"content-type", "application/json"}]
    options = [:with_body, timeout: @timeout, recv_timeout: @timeout]

    case :hackney.post(url, headers, body, options) do
      {:ok, status, _headers, response} -> {:ok, status, response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp httpc(url, body) do
    request =
      {String.to_charlist(url), [{~c"user-agent", ~c"monitorex"}], ~c"application/json", body}

    tls = if url =~ ~r/^https:/i, do: [ssl: TLS.client_options()], else: []
    options = [timeout: @timeout, connect_timeout: @timeout, autoredirect: false] ++ tls

    case :httpc.request(:post, request, options, body_format: :binary) do
      {:ok, {{_version, status, _reason}, _headers, response}} -> {:ok, status, response}
      {:error, reason} -> {:error, reason}
    end
  end
end
