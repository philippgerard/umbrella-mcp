defmodule Mcp.Tools.HealthObserveSymptom do
  @moduledoc "Record a possible symptom inferred by an agent from conversation or imported evidence. The row starts unconfirmed, requires confidence 0..1, and is excluded from summaries/timeline until reviewed. Preserve the raw wording in symptom. A pending normalization_status means the observation was saved and background terminology is still running. Call health.get_symptom_taxonomy once and pass a clear existing mapping as canonical_symptom to avoid an extra LLM call; the server rejects unknown or conflicting hints. Without a hint, exact types, aliases, and cached decisions resolve locally first. Only the short symptom label—not notes or transcript—is eligible for the internal LLM fallback. Use health.report_symptom when the user explicitly stated it. One symptom per call. Do not infer or store a diagnosis."

  use Anubis.Server.Component, type: :tool, scopes: ["health:log"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  @impl Mcp.Tool
  def name, do: "health.observe_symptom"

  @impl Mcp.Tool
  def scopes, do: ["health:log"]

  schema do
    field :symptom, :string,
      required: true,
      description: "Short possible symptom label, not a diagnosis; max 100 bytes."

    field :canonical_symptom, :string,
      required: false,
      description:
        "Optional exact canonical value from health.get_symptom_taxonomy. It selects an existing type only; it cannot create one."

    field :confidence, {:either, {:float, :integer}},
      required: true,
      description: "Inference confidence, 0..1."

    field :severity, {:either, {:float, :integer}},
      required: false,
      description: "0..10, only when supported by evidence."

    field :state, :string, required: false, description: "present (default) or resolved."
    field :body_area, :string, required: false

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
    Mcp.Health.observe_symptom(s(params), Mcp.Observation.caller(frame))
    |> Mcp.Tools.ObservationReply.reply(frame)
  end
end
