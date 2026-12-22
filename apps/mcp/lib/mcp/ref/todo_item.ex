defmodule Mcp.Ref.TodoItem do
  @moduledoc false

  @behaviour Mcp.Ref.Target

  @target_type :todo_item
  @required_scope "todo:read"

  def host, do: "todo"
  def kind, do: "item"
  def target_type, do: @target_type
  def required_scope, do: @required_scope
  def capabilities, do: []
  def valid_id?(id), do: Mcp.Todos.valid_public_id?(id)

  def resolve(%Mcp.Ref{id: public_id}) do
    Mcp.Todos.resolve_ref(public_id)
  end

  def summary(%Mcp.Ref{id: public_id}) do
    Mcp.Todos.ref_summary(public_id)
  end
end
