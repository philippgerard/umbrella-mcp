defmodule Mcp.Health.Withings.SourceIdentity do
  @moduledoc false

  alias Mcp.Health.CanonicalHash

  @prefix "account:"
  @digest_size 64

  def from_oauth(%{"userid" => user_id}), do: from_user_id(user_id)
  def from_oauth(%{userid: user_id}), do: from_user_id(user_id)
  def from_oauth(_response), do: {:error, "invalid_source_identity"}

  def valid_connection_id?(connection_id) when is_binary(connection_id) do
    case connection_id do
      <<@prefix, digest::binary-size(@digest_size)>> ->
        String.match?(digest, ~r/\A[0-9a-f]{64}\z/)

      _ ->
        false
    end
  end

  def valid_connection_id?(_connection_id), do: false

  defp from_user_id(user_id) when is_integer(user_id) and user_id > 0,
    do: connection_id(user_id)

  defp from_user_id(user_id) when is_binary(user_id) do
    case Integer.parse(user_id) do
      {parsed, ""} when parsed > 0 -> connection_id(parsed)
      _ -> {:error, "invalid_source_identity"}
    end
  end

  defp from_user_id(_user_id), do: {:error, "invalid_source_identity"}

  defp connection_id(user_id) do
    digest = CanonicalHash.sha256(["withings", to_string(user_id)])
    {:ok, @prefix <> digest}
  end
end
