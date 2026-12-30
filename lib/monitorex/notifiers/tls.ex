defmodule Monitorex.Notifiers.TLS do
  @moduledoc false

  @doc """
  Client options that check the certificate, by default against the trusted ones of
  the system. `custom` replaces single options.
  """
  @spec client_options(keyword()) :: keyword()
  def client_options(custom \\ []) do
    trusted =
      if custom[:cacertfile] || custom[:cacerts],
        do: [],
        else: [cacerts: :public_key.cacerts_get()]

    [
      verify: :verify_peer,
      depth: 5,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]
    |> Keyword.merge(trusted)
    |> Keyword.merge(custom)
  end
end
