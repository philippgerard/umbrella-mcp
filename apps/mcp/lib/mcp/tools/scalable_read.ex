defmodule Mcp.Tools.ScalableRead do
  @moduledoc "Call one fixed, published Scalable read operation. First call scalable.list_capabilities and copy the chosen operation's live inputSchema; pass only that schema's fields in arguments. Mutation, savings-plan change, watchlist/alert change, preview, submission, and cancellation operations are rejected even if the upstream server advertises them."

  use Anubis.Server.Component, type: :tool, scopes: ["scalable:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "scalable.read"

  @impl Mcp.Tool
  def scopes, do: ["scalable:read"]

  schema do
    field :operation, :string,
      required: true,
      description:
        "One operation returned by scalable.list_capabilities (for example list_accessible_portfolios or get_security_quote)."

    field :arguments, :map,
      required: false,
      description: "Arguments matching that operation's live inputSchema; defaults to {}."
  end

  @impl true
  def execute(%{operation: operation} = params, frame) do
    response =
      case Mcp.Scalable.read(operation, Map.get(params, :arguments, %{})) do
        {:ok, result} -> Response.json(Response.tool(), result)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
