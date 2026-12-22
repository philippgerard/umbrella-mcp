defmodule Mcp.Tools.HealthGetSymptomTaxonomy do
  @moduledoc "Return the current canonical symptom vocabulary and its revision for health.report_symptom and health.observe_symptom. Cache this small response for the conversation. Preserve the user's wording in symptom and, when the mapping is clear, send an exact canonical_values member as canonical_symptom to avoid normalization LLM work. This endpoint exposes terminology only, never observations or learned raw aliases. New canonical types are created only through explicit review, never by a caller hint."

  use Anubis.Server.Component, type: :tool, scopes: ["health:log"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "health.get_symptom_taxonomy"

  @impl Mcp.Tool
  def scopes, do: ["health:log"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    {:reply, Response.json(Response.tool(), Mcp.Health.symptom_taxonomy()), frame}
  end
end
