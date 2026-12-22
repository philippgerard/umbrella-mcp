defmodule Mcp.Tools.MoodGetTaxonomy do
  @moduledoc "Return the current canonical mood-label vocabulary and its revision for mood.report and mood.observe. Cache this small response for the conversation. Preserve raw labels and, when mappings are clear, send an object mapping each raw label to an exact canonical_values member as canonical_labels to avoid normalization LLM work. This endpoint exposes terminology only, never observations or learned raw aliases. New canonical types are created only through explicit review, never by a caller hint."

  use Anubis.Server.Component, type: :tool, scopes: ["mood:write"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "mood.get_taxonomy"

  @impl Mcp.Tool
  def scopes, do: ["mood:write"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    {:reply, Response.json(Response.tool(), Mcp.Mood.taxonomy()), frame}
  end
end
