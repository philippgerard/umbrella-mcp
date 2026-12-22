defmodule Mcp.Providers.ConnectKey do
  @moduledoc """
  Owner connect-key: a short-lived HMAC token (no Phoenix dep in the domain layer)
  minted by the tailnet, owner-authed Console and verified at
  `/oauth/<provider>/start` before the redirect to an external provider. Shared by
  every OAuth provider adapter (health/whoop, health/withings, parqet) so the
  sign/verify, constant-time compare, and fail-closed + domain-separated key
  derivation live in ONE place instead of being copy-pasted per provider.

  Token = `base64url("<provider>|<exp_ms>") <> "." <> base64url(HMAC)`. The HMAC key
  is a per-purpose subkey derived from the endpoint `secret_key_base` (never the raw
  signer that also signs session cookies; fail closed if unset). `label` is the
  caller's stable domain-separation tag (e.g. `"mcp.parqet.connect.v1"`) — keep it
  constant per provider so previously-minted keys keep verifying.
  """

  @doc "Mint a connect-key bound to `provider`, valid `max_age_s` seconds, keyed by `label`."
  @spec sign(term(), String.t(), integer()) :: String.t()
  def sign(provider, label, max_age_s) do
    payload = "#{provider}|#{now_ms() + max_age_s * 1000}"
    mac = :crypto.mac(:hmac, :sha256, secret(label), payload)
    Base.url_encode64(payload, padding: false) <> "." <> Base.url_encode64(mac, padding: false)
  end

  @doc "Verify a connect-key is well-formed, signature-valid, bound to `provider`, and unexpired."
  @spec verify(term(), String.t(), term()) :: :ok | :error
  def verify(provider, label, token) when is_binary(token) do
    with [p64, m64] <- String.split(token, ".", parts: 2),
         {:ok, payload} <- Base.url_decode64(p64, padding: false),
         {:ok, mac} <- Base.url_decode64(m64, padding: false),
         expected = :crypto.mac(:hmac, :sha256, secret(label), payload),
         true <- secure_eq(mac, expected),
         [pv, exp] <- String.split(payload, "|", parts: 2),
         {exp_ms, ""} <- Integer.parse(exp) do
      if pv == to_string(provider) and exp_ms > now_ms(), do: :ok, else: :error
    else
      _ -> :error
    end
  end

  def verify(_provider, _label, _token), do: :error

  # Per-purpose HMAC subkey from the endpoint secret_key_base. Fail closed (never a
  # forgeable hardcoded secret) and domain-separated from the raw signer.
  defp secret(label) do
    base =
      Application.get_env(:mcp_web, McpWeb.ConsoleEndpoint)[:secret_key_base] ||
        Application.get_env(:mcp_web, McpWeb.Endpoint)[:secret_key_base] ||
        raise "secret_key_base is not configured (#{label} connect-key derivation)"

    :crypto.mac(:hmac, :sha256, label, base)
  end

  defp now_ms, do: System.system_time(:millisecond)

  defp secure_eq(a, b) when byte_size(a) == byte_size(b),
    do: :crypto.hash(:sha256, a) == :crypto.hash(:sha256, b)

  defp secure_eq(_, _), do: false
end
