defmodule Monitorex.Notifiers.Email do
  @moduledoc """
  SMTP email notifier.

  Sends a plain-text email alert via the configured SMTP relay.
  Requires `{:gen_smtp, "~> 1.2"}` in the dependencies of your application.

  ## Configuration

      config :monitorex, :smtp,
        relay: "smtp.example.com",
        username: "alerts@example.com",
        password: "secret",
        from: "monitorex@example.com",
        to: ["oncall@example.com"]

    * `:relay` — host name of the SMTP server (default: `"localhost"`)
    * `:port` — default: `587`
    * `:username`, `:password` — without both, the notifier does not log in
    * `:from` — sender (default: `"monitorex@localhost"`)
    * `:to` — an address or a list of addresses, for alert rules without
      `:notifiers` of their own

  With a user name and password, the connection must use STARTTLS with a trusted
  certificate, or nothing is sent. Without them, STARTTLS is used if the server
  offers it. These options of `gen_smtp` change that: `:ssl` (`true` for servers
  that expect TLS from the start, usually on port 465), `:tls`, `:auth`,
  `:tls_options` (for example `[cacertfile: "/path/ca.pem"]`), `:sockopts`,
  `:hostname`, `:retries`, `:timeout` and `:no_mx_lookups`.

  The older settings `:smtp_relay`, `:smtp_port`, `:smtp_username`,
  `:smtp_password` and `:alert_from_email` still work for values that `:smtp`
  does not contain.
  """

  @behaviour Monitorex.Notifier

  require Logger

  alias Monitorex.Notifiers.TLS

  # Optional dependency
  @compile {:no_warn_undefined, [:gen_smtp_client, :mimemail, :smtp_util]}

  @older_settings [
    relay: :smtp_relay,
    port: :smtp_port,
    username: :smtp_username,
    password: :smtp_password,
    from: :alert_from_email
  ]

  @passed_options [
    :port,
    :ssl,
    :tls,
    :auth,
    :sockopts,
    :hostname,
    :retries,
    :timeout,
    :no_mx_lookups
  ]

  @doc """
  Sends the alert. `config` is an address, a list of addresses, or a map with them
  under `:to`. Without an address, the `:to` of the `:smtp` configuration is used.
  """
  @impl true
  def notify(alert, config) when is_map(config) or is_binary(config) or is_list(config) do
    settings = settings()

    with :ok <- check_dependency(),
         {:ok, to} <- recipients(config, settings),
         {:ok, [from | _]} <- addresses(settings.from) do
      message = message(alert, settings.from, Enum.join(to, ", "))

      {from, to, message}
      |> :gen_smtp_client.send_blocking(client_options(settings))
      |> result(to)
    else
      {:error, reason} -> failed(reason)
    end
  end

  @doc false
  # The recipients for rules without notifiers of their own
  def default_recipients, do: List.wrap(settings()[:to])

  # ── Settings ──

  defp settings do
    defaults = %{relay: "localhost", port: 587, from: "monitorex@localhost"}

    older =
      for {name, key} <- @older_settings, do: {name, Application.get_env(:monitorex, key)}

    smtp = Enum.to_list(Application.get_env(:monitorex, :smtp) || [])

    (older ++ smtp)
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
    |> Enum.into(defaults)
  end

  defp client_options(settings) do
    login = login(settings)

    tls =
      cond do
        settings[:ssl] -> :never
        login != [] -> :always
        true -> :if_available
      end

    # The certificate must be the one of the configured relay, so do not look for
    # another host in its MX records
    defaults = [
      tls: tls,
      auth: if(login == [], do: :never, else: :always),
      no_mx_lookups: true
    ]

    options = Keyword.merge(defaults, settings |> Map.take(@passed_options) |> Map.to_list())
    tls_options = tls_options(settings, options)

    # gen_smtp reads the TLS options of a connection that starts with TLS from :sockopts
    sockopts = if options[:ssl], do: tls_options, else: []

    [relay: to_string(settings.relay), tls_options: tls_options] ++
      login ++ Keyword.update(options, :sockopts, sockopts, &(sockopts ++ &1))
  end

  defp login(%{username: username, password: password}),
    do: [username: username, password: password]

  defp login(_settings), do: []

  defp tls_options(settings, options) do
    custom = settings[:tls_options] || []

    if options[:tls] == :always or options[:ssl] do
      settings.relay |> server_name() |> Keyword.merge(custom) |> TLS.client_options()
    else
      # When TLS is optional, checking the certificate protects nothing: whoever can
      # present another certificate can also hide that the server offers TLS
      Keyword.merge([verify: :verify_none], custom)
    end
  end

  # An IP address is not a valid server name
  defp server_name(relay) do
    relay = relay |> to_string() |> String.to_charlist()

    case :inet.parse_address(relay) do
      {:ok, _address} -> []
      {:error, _} -> [server_name_indication: relay]
    end
  end

  defp check_dependency do
    if Code.ensure_loaded?(:gen_smtp_client), do: :ok, else: {:error, :gen_smtp_not_installed}
  end

  # ── Addresses ──

  defp recipients(config, settings) do
    to = if is_map(config), do: config[:to] || config["to"], else: config

    case List.wrap(to || settings[:to]) do
      [] -> {:error, :no_recipient}
      to -> to |> Enum.join(", ") |> addresses()
    end
  end

  # The addresses without names, as the SMTP commands need them
  defp addresses(text) do
    case :smtp_util.parse_rfc5322_addresses(text) do
      {:ok, [_ | _] = parsed} -> {:ok, Enum.map(parsed, fn {_name, address} -> "#{address}" end)}
      _ -> {:error, {:invalid_address, text}}
    end
  end

  # ── Message ──

  defp message(alert, from, to) do
    subject = "[Monitorex] #{alert.alert_name} on #{alert.host}"

    body = """
    Monitorex Alert Fired
    =====================

    Alert:     #{alert.alert_name}
    Host:      #{alert.host}
    Metric:    #{alert.metric}
    Value:     #{format_value(alert.value)}
    Threshold: #{format_value(alert.threshold)} (#{alert.operator})
    Reason:    #{alert.reason}
    Time:      #{DateTime.to_string(DateTime.from_unix!(alert.timestamp))}
    """

    headers = [
      {"From", from},
      {"To", to},
      # A line break would start another header
      {"Subject", String.replace(subject, ~r/[\r\n]+/, " ")}
    ]

    params = %{content_type_params: [{"charset", "utf-8"}]}
    :mimemail.encode({"text", "plain", headers, params, String.replace(body, ~r/\r?\n/, "\r\n")})
  end

  # ── Result ──

  defp result({:error, _type, {:permanent_failure, _host, reason}}, to) do
    Logger.warning(
      "Email notifier: permanent SMTP failure to #{Enum.join(to, ", ")}: #{inspect(reason)}"
    )

    {:error, :smtp_permanent_failure}
  end

  defp result({:error, _type, reason}, _to), do: failed(reason)
  defp result({:error, reason}, _to), do: failed(reason)
  # The receipt of the server
  defp result(_receipt, _to), do: :ok

  defp failed(:gen_smtp_not_installed) do
    Logger.warning(
      "Email notifier: the :gen_smtp package is not installed. " <>
        ~s(Add {:gen_smtp, "~> 1.2"} to the dependencies of your application.)
    )

    {:error, :gen_smtp_not_installed}
  end

  defp failed(reason) do
    Logger.warning("Email notifier failed: #{inspect(reason)}")
    {:error, reason}
  end

  defp format_value(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 4)
  defp format_value(v), do: to_string(v)
end
