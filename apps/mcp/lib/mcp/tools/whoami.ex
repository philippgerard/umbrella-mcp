defmodule Mcp.Tools.Whoami do
  @moduledoc "Reports the current connection's subject and granted scopes."
  use Anubis.Server.Component, type: :tool, scopes: ["mcp:read"]

  use Mcp.Tool

  alias Anubis.Server.Frame
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "mcp.whoami"

  @impl Mcp.Tool
  def scopes, do: ["mcp:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    subject = Frame.subject(frame) || "unknown"
    scopes = Frame.scopes(frame)

    text = "subject: #{subject}\ngranted scopes: #{Enum.join(scopes, ", ")}"
    {:reply, Response.text(Response.tool(), text), frame}
  end
end
