defmodule Mcp.Tools.HealthGetSymptoms do
  @moduledoc "List symptom observations newest-first, including raw and canonical symptom wording, normalization metadata, bounded caller provenance, and evidence review state. Filter by calendar-valid local-date bounds (YYYY-MM-DD), raw or canonical symptom, evidence_kind (reported|observed), review_status (confirmed|unconfirmed|rejected), normalization_status (pending|paused|accepted|proposed|unmapped), or state (present|resolved). If both date bounds are present, from must not be after to. Unlike summaries, this review-oriented endpoint includes unconfirmed and rejected rows by default. Responses retain source plus recorder/reviewer identity and the client retry id for provenance and idempotency; the storage-only connection_id column and raw source_event_id name are not returned."

  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1, validated_response: 3]

  @impl Mcp.Tool
  def name, do: "health.get_symptoms"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string,
      required: false,
      description: "Earliest local date as a calendar-valid YYYY-MM-DD."

    field :to, :string,
      required: false,
      description: "Latest local date as a calendar-valid YYYY-MM-DD; must be on or after from."

    field :symptom, :string, required: false
    field :evidence_kind, :string, required: false, description: "reported or observed."

    field :review_status, :string,
      required: false,
      description: "confirmed, unconfirmed, or rejected."

    field :normalization_status, :string,
      required: false,
      description: "pending, paused while rejected, accepted, proposed, or unmapped."

    field :state, :string, required: false, description: "present or resolved."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 500 (default 100)."
  end

  @impl true
  def execute(params, frame) do
    response =
      validated_response(:symptoms, params, fn params ->
        rows = Mcp.Health.get_symptoms(s(params))
        %{"count" => length(rows), "symptoms" => rows}
      end)

    {:reply, response, frame}
  end
end
