defmodule Mcp.Tools.ScalableStatus do
  @moduledoc "Show whether Scalable Capital is connected, token expiry, granted OAuth scope, and the last refresh error. Read-only; use scalable.connect_url when disconnected."

  use Anubis.Server.Component, type: :tool, scopes: ["scalable:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "scalable.status"

  @impl Mcp.Tool
  def scopes, do: ["scalable:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    {:reply, Response.json(Response.tool(), Mcp.Scalable.OAuth.connection_status()), frame}
  end
end
