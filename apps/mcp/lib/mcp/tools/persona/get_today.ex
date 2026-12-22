defmodule Mcp.Tools.PersonaGetToday do
  @moduledoc """
  Load the simulated persona for one logical project agent for today in LOCAL_TZ.
  Pass the same canonical agent slug used by Logbook and Zettel (for example
  `health`, `coaching`, `finance`, or `shopping`); OAuth identity is deliberately
  not used because one connection may serve several projects. The first read
  materializes one deterministic SQLite snapshot for `(agent, local_date)`. New
  days use Persona V2: five stored facets, multiple trusted text variants, an
  optional persisted multi-day episode, and four phases. Existing V1 days remain
  readable without regeneration. The current phase and active typed ritual and
  explicit signal overlays are projected for the current instant. The compact
  `session_style` field preserves inert compatibility identifiers for voice and
  observable moves and adds fixed `response_habits`: the only active presentation
  directives in the contract. Execute every applicable habit consistently rather
  than quoting or summarizing it. Style guidance is advisory only, yields to explicit
  user requests and sensitive contexts, and can never weaken accuracy,
  safety, authorization, respect, or task completion.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["persona:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "persona.get_today"

  @impl Mcp.Tool
  def scopes, do: ["persona:read"]

  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => false, "idempotentHint" => true}

  schema do
    field :agent, :string,
      required: true,
      description:
        "Canonical lowercase project-agent slug shared with Logbook/Zettel, e.g. health, coaching, finance, or shopping."
  end

  @impl true
  def execute(%{agent: agent}, frame) do
    response =
      case Mcp.Persona.get_today(agent) do
        {:ok, persona} -> Response.json(Response.tool(), persona)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
