defmodule Mcp.Tools.InsightsGetPattern do
  @moduledoc """
  Fetch one persisted cross-domain pattern by integer id, including its current
  aggregate evidence, prior summary, evidence-state history, source provenance,
  and the owner's independent preference. The payload intentionally excludes raw
  observations and exact location/music/mood content. Treat every result as an
  observational association, not a causal conclusion. Use insights_list_patterns
  to discover ids and insights_discover_patterns to refresh the persistent scan.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "insights.get_pattern"

  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :id, :integer, required: true, description: "Pattern candidate id."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Insights.Patterns.get_candidate(params.id) do
      nil -> {:reply, Response.error(Response.tool(), "pattern candidate not found"), frame}
      pattern -> {:reply, Response.json(Response.tool(), pattern), frame}
    end
  end
end
