defmodule Mcp.Tools.ScalableConnectUrl do
  @moduledoc "Create a short-lived, owner-bound browser URL for connecting one Scalable Capital account through OAuth + PKCE. First activate MCP access in Scalable under Profile > Security, then open the returned URL yourself. An existing binding must be disconnected in Console before another account can be linked."

  use Anubis.Server.Component, type: :tool, scopes: ["scalable:write"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "scalable.connect_url"

  @impl Mcp.Tool
  def scopes, do: ["scalable:write"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    response =
      if Mcp.Scalable.OAuth.connected?() do
        Response.error(
          Response.tool(),
          "Scalable is already connected. Disconnect it in Console before relinking."
        )
      else
        Response.json(Response.tool(), %{
          "url" => Mcp.Scalable.OAuth.connect_url(),
          "expires_in_seconds" => 600,
          "note" =>
            "First activate MCP access in Scalable under Profile > Security, then open this owner-bound URL in a browser."
        })
      end

    {:reply, response, frame}
  end
end
