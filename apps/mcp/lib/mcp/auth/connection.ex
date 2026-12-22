defmodule Mcp.Auth.Connection do
  @moduledoc """
  Stable private owner keys for connection-bound MCP continuations. OAuth
  refreshes preserve the client and subject. Service tokens use their immutable
  database row because multiple credentials can share a display name.
  """

  def owner_key(%{sub: "service:" <> _} = claims) do
    case Map.get(claims, :service_token_id) || get_in(claims, [:raw_claims, :service_token_id]) do
      id when is_integer(id) and id > 0 -> digest({:service_token, id})
      _ -> nil
    end
  end

  def owner_key(%{sub: sub, client_id: client})
      when is_binary(sub) and byte_size(sub) > 0 and is_binary(client) and byte_size(client) > 0 do
    digest({:oauth, sub, client})
  end

  def owner_key(_claims), do: nil

  defp digest(identity) do
    :crypto.hash(:sha256, :erlang.term_to_binary(identity)) |> Base.encode16(case: :lower)
  end
end
