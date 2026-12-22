defmodule Mcp.Tools.InsightsListPatternRuns do
  @moduledoc """
  List bounded terminal pattern scan history newest-first, including canonical
  versus diagnostic kind, authoritative flag, readiness, rejection funnel,
  feature coverage, provider/source aggregates, warnings, and scan receipt id.
  This returns aggregate diagnostics only, never raw daily observations.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "insights.list_pattern_runs"

  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :scan_kind, :string,
      required: false,
      description: "Optional canonical or diagnostic filter."

    field :limit, :integer,
      required: false,
      description: "Max terminal runs (default 20, max 50)."
  end

  @impl true
  def execute(params, frame) do
    scan_kind = Map.get(params, :scan_kind)

    if is_nil(scan_kind) or scan_kind in ["canonical", "diagnostic"] do
      opts =
        [scan_kind: scan_kind, limit: Map.get(params, :limit, 20)]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      runs = Mcp.Insights.Patterns.list_runs(opts)
      {:reply, Response.json(Response.tool(), %{"count" => length(runs), "runs" => runs}), frame}
    else
      {:reply, Response.error(Response.tool(), "scan_kind must be canonical or diagnostic"),
       frame}
    end
  end
end
