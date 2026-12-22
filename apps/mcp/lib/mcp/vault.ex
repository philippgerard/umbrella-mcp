defmodule Mcp.Vault do
  @moduledoc """
  Cloak vault for the encrypted secrets store (AES-256-GCM). The master key comes
  from `config :mcp, Mcp.Vault, key:` — in prod that is `SECRETS_KEY` (base64, 32
  bytes) when set, else derived from `SECRET_KEY_BASE`; in dev/test a fixed
  config default. Started in the supervision tree before the store is used.
  """
  use Cloak.Vault, otp_app: :mcp

  @impl GenServer
  def init(config) do
    key = Keyword.fetch!(config, :key)

    config =
      Keyword.put(config, :ciphers,
        default: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: key, iv_length: 12}
      )

    {:ok, config}
  end
end
