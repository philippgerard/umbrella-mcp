defmodule Mcp.Tools.ScalableListCapabilities do
  @moduledoc "List the Scalable read operations currently available to the connected account, including their live input schemas. Availability varies by account and rollout. This never grants or exposes execution of mutations or orders; use the returned schema before scalable.read."

  use Anubis.Server.Component, type: :tool, scopes: ["scalable:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "scalable.list_capabilities"

  @impl Mcp.Tool
  def scopes, do: ["scalable:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    response =
      case Mcp.Scalable.list_capabilities() do
        {:ok, capabilities} -> Response.json(Response.tool(), capabilities)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
