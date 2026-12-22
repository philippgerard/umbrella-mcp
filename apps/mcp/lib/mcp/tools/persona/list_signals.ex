defmodule Mcp.Tools.PersonaListSignals do
  @moduledoc """
  List the fixed Persona V2 context-signal families and allowed buckets.

  Signals are explicit, typed, expiring, Persona-local overlays. The catalog
  describes their bounded presentation effects and trusted instructions. No
  signal is inferred from conversation text or read automatically from Calendar,
  Todo, Weather, or another provider context. Use `persona.record_signal` with
  one returned family and bucket.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["persona:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "persona.list_signals"

  @impl Mcp.Tool
  def scopes, do: ["persona:read"]

  schema do
  end

  @impl true
  def execute(_params, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Persona.list_signals()), frame}
end
