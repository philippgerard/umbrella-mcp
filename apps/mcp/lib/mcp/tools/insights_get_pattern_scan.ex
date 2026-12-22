defmodule Mcp.Tools.InsightsGetPatternScan do
  @moduledoc """
  Poll one queued pattern discovery request by the durable `scan_id` returned by
  insights_discover_patterns. Returns only lifecycle state, bounded parameters,
  privacy-safe failure codes/summaries, timestamps, and the terminal run id.
  Use insights_get_pattern_run after completion for readiness and evidence.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "insights.get_pattern_scan"

  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :scan_id, :string, required: true, description: "Durable pattern scan UUID."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Insights.Patterns.scan_status(params.scan_id) do
      {:ok, status} -> {:reply, Response.json(Response.tool(), status), frame}
      {:error, message} -> {:reply, Response.error(Response.tool(), message), frame}
    end
  end
end
