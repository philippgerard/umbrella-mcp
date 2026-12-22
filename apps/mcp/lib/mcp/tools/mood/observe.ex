defmodule Mcp.Tools.MoodObserve do
  @moduledoc "Record a possible mood inferred by an agent from conversation or imported evidence. The row starts unconfirmed, requires confidence 0..1, and is excluded from summaries/timeline until reviewed. Preserve raw labels. Unresolved labels can return pending while a background job finishes terminology. Call mood.get_taxonomy once and pass clear existing mappings in canonical_labels to avoid an extra LLM call; the server rejects unknown or conflicting hints. Without hints, exact types, aliases, and cached decisions resolve locally first. Only the short labels—not notes or transcript—are eligible for the internal LLM fallback. Use mood.report when the user explicitly stated or rated the mood. Provide at least one dimension or label."

  use Anubis.Server.Component, type: :tool, scopes: ["mood:write"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  @impl Mcp.Tool
  def name, do: "mood.observe"

  @impl Mcp.Tool
  def scopes, do: ["mood:write"]

  schema do
    field :confidence, {:either, {:float, :integer}},
      required: true,
      description: "Inference confidence, 0..1."

    field :valence, {:either, {:float, :integer}},
      required: false,
      description: "1 very unpleasant, 5 neutral, 9 very pleasant."

    field :arousal, {:either, {:float, :integer}},
      required: false,
      description: "1 very low activation, 5 moderate, 9 very high."

    field :stress, {:either, {:float, :integer}}, required: false, description: "0..10."
    field :energy, {:either, {:float, :integer}}, required: false, description: "0..10."
    field :labels, {:list, :string}, required: false

    field :canonical_labels, :map,
      required: false,
      description:
        "Optional map from each raw label to an exact canonical value from mood.get_taxonomy. Unknown values cannot create types."

    field :notes, :string,
      required: false,
      description: "Brief rationale; avoid unnecessary transcript excerpts."

    field :observed_at, :string,
      required: false,
      description: "ISO 8601 timestamp with offset; defaults to now."

    field :basis, :string,
      required: false,
      description: "conversation_inference (default), imported_observation, or other."

    field :client_request_id, :string,
      required: false,
      description: "Stable caller-generated retry key."
  end

  @impl true
  def execute(params, frame) do
    Mcp.Mood.observe(s(params), Mcp.Observation.caller(frame))
    |> Mcp.Tools.ObservationReply.reply(frame)
  end
end
