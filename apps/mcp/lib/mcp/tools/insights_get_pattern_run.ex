defmodule Mcp.Tools.InsightsGetPatternRun do
  @moduledoc """
  Fetch one terminal pattern run and a bounded slice of its immutable aggregate
  evidence. The run explains readiness, source completeness, rejection counts,
  and whether it was authoritative. Diagnostic evidence never implies that a
  user-facing candidate changed. Observational associations are not causal.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "insights.get_pattern_run"

  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :id, :integer, required: true, description: "Terminal pattern run id."

    field :evidence_limit, :integer,
      required: false,
      description: "Max immutable evidence rows (default 100, max 500)."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Insights.Patterns.get_run(params.id) do
      nil ->
        {:reply, Response.error(Response.tool(), "pattern run not found"), frame}

      run ->
        evidence =
          Mcp.Insights.Patterns.list_run_evidence(params.id,
            limit: Map.get(params, :evidence_limit, 100)
          )

        result =
          run |> Map.put("evidence", evidence) |> Map.put("evidence_count", length(evidence))

        {:reply, Response.json(Response.tool(), result), frame}
    end
  end
end
