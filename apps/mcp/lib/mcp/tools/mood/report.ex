defmodule Mcp.Tools.MoodReport do
  @moduledoc "Record mood the user explicitly stated or directly rated. Reports are confirmed immediately. Preserve raw labels. Unresolved labels can return pending while a background job finishes terminology. Call mood.get_taxonomy once and, when mappings are clear, pass canonical_labels as a raw-label to exact canonical-value object; valid hints avoid an extra LLM call and can never create types. Without hints, exact types, known aliases, and cached decisions resolve locally before the internal LLM fallback. Only high-confidence model matches to existing canonical types enter label aggregates automatically; proposals remain reviewable. Notes are never sent for normalization. Use mood.observe for an agent inference. Provide at least one dimension or label: valence/arousal use 1..9; stress/energy use 0..10. client_request_id makes retries idempotent for this connection."

  use Anubis.Server.Component, type: :tool, scopes: ["mood:write"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  @impl Mcp.Tool
  def name, do: "mood.report"

  @impl Mcp.Tool
  def scopes, do: ["mood:write"]

  schema do
    field :valence, {:either, {:float, :integer}},
      required: false,
      description: "1 very unpleasant, 5 neutral, 9 very pleasant."

    field :arousal, {:either, {:float, :integer}},
      required: false,
      description: "1 very low activation, 5 moderate, 9 very high."

    field :stress, {:either, {:float, :integer}}, required: false, description: "0..10."
    field :energy, {:either, {:float, :integer}}, required: false, description: "0..10."

    field :labels, {:list, :string},
      required: false,
      description: "Short labels such as sad, anxious, calm, or hopeful."

    field :canonical_labels, :map,
      required: false,
      description:
        "Optional map from each raw label to an exact canonical value from mood.get_taxonomy. Unknown values cannot create types."

    field :notes, :string,
      required: false,
      description: "Brief context; avoid unnecessary transcript excerpts."

    field :observed_at, :string,
      required: false,
      description: "ISO 8601 timestamp with offset; defaults to now."

    field :basis, :string,
      required: false,
      description: "explicit_statement (default), prompted_rating, or manual."

    field :client_request_id, :string,
      required: false,
      description: "Stable caller-generated retry key."
  end

  @impl true
  def execute(params, frame) do
    Mcp.Mood.report(s(params), Mcp.Observation.caller(frame))
    |> Mcp.Tools.ObservationReply.reply(frame)
  end
end
