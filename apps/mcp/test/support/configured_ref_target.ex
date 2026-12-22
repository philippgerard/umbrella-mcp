defmodule Mcp.TestSupport.ConfiguredRefTarget do
  @behaviour Mcp.Ref.Target

  def host, do: "fixture"
  def kind, do: "item"
  def target_type, do: :fixture_item
  def required_scope, do: "fixture:read"
  def capabilities, do: [:evidence]

  def valid_id?(id) when is_binary(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))
  def valid_id?(_id), do: false

  def resolve(%Mcp.Ref{uri: uri, id: id}), do: {:ok, payload(uri, id)}
  def summary(%Mcp.Ref{uri: uri, id: id}), do: {:ok, payload(uri, id)}

  defp payload(uri, id) do
    %{
      "ref" => uri,
      "target_type" => "fixture.item",
      "public_uuid" => id,
      "status" => "active"
    }
  end
end
