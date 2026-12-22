defmodule Mcp.Ref.VaultDocument do
  @moduledoc false

  @behaviour Mcp.Ref.Target

  @target_type :vault_document
  @required_scope "vault:read"

  def host, do: "vault"
  def kind, do: "document"
  def target_type, do: @target_type
  def required_scope, do: @required_scope
  def capabilities, do: [:evidence]
  def valid_id?(id), do: Mcp.Documents.valid_public_uuid?(id)

  def resolve(%Mcp.Ref{id: uuid}) do
    Mcp.Documents.resolve_ref(uuid)
  end

  def summary(%Mcp.Ref{id: uuid}) do
    Mcp.Documents.ref_summary(uuid)
  end
end
