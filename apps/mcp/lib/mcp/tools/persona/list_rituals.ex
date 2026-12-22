defmodule Mcp.Tools.PersonaListRituals do
  @moduledoc """
  List the fixed ritual codes that may temporarily color a project agent's
  simulated persona. Rituals are typed, local, time-bounded overlays; they never
  store caller-supplied narrative text and never change authority or factual
  behavior. Use `persona.perform_ritual` with one returned code.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["persona:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "persona.list_rituals"

  @impl Mcp.Tool
  def scopes, do: ["persona:read"]

  schema do
  end

  @impl true
  def execute(_params, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Persona.list_rituals()), frame}
end
