defmodule Mcp.Tools.HealthReportSymptom do
  @moduledoc "Record a symptom the user explicitly stated or directly rated. Self-reports are confirmed immediately. Preserve the raw wording in symptom. A pending normalization_status means the observation was saved and background terminology is still running. Call health.get_symptom_taxonomy once and, when the mapping is clear, pass one of its exact canonical_values as canonical_symptom; a valid hint avoids an extra LLM call and can never create a type. Without a hint, exact types, known aliases, and cached decisions resolve locally before the internal LLM fallback. Only high-confidence model matches to an existing canonical type enter canonical aggregates automatically; proposals remain reviewable. Notes are never sent for normalization. Use health.observe_symptom instead for an agent inference. One symptom per call; severity is 0 (none) to 10 (worst imaginable), and state is present or resolved. client_request_id makes retries idempotent for this connection. This records a symptom, never a diagnosis."

  use Anubis.Server.Component, type: :tool, scopes: ["health:log"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  @impl Mcp.Tool
  def name, do: "health.report_symptom"

  @impl Mcp.Tool
  def scopes, do: ["health:log"]

  schema do
    field :symptom, :string,
      required: true,
      description: "Short user-expressed symptom label, not a diagnosis; max 100 bytes."

    field :canonical_symptom, :string,
      required: false,
      description:
        "Optional exact canonical value from health.get_symptom_taxonomy. It selects an existing type only; it cannot create one."

    field :severity, {:either, {:float, :integer}}, required: false, description: "0..10."
    field :state, :string, required: false, description: "present (default) or resolved."
    field :body_area, :string, required: false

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
    Mcp.Health.report_symptom(s(params), Mcp.Observation.caller(frame))
    |> Mcp.Tools.ObservationReply.reply(frame)
  end
end
