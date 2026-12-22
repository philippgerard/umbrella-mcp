defmodule Mcp.Health.AppleHealth.SourceIdentity do
  @moduledoc false

  alias Mcp.Health.CanonicalHash

  @connection_prefix "account:"
  @installation_prefix "installation:"
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  def connection_id do
    @connection_prefix <> CanonicalHash.sha256(["apple_health", "primary_health_store"])
  end

  def installation_ref(installation_id) when is_binary(installation_id) do
    normalized = installation_id |> String.trim() |> String.downcase()

    if Regex.match?(@uuid, normalized) do
      {:ok, @installation_prefix <> CanonicalHash.sha256(["apple_health", normalized])}
    else
      {:error, "invalid_installation_id"}
    end
  end

  def installation_ref(_installation_id), do: {:error, "invalid_installation_id"}

  def valid_connection_id?(connection_id) when is_binary(connection_id) do
    case connection_id do
      <<@connection_prefix, digest::binary-size(64)>> ->
        Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)

      _ ->
        false
    end
  end

  def valid_connection_id?(_connection_id), do: false
end
