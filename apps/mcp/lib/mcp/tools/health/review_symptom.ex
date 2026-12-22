defmodule Mcp.Tools.HealthReviewSymptom do
  @moduledoc "Confirm or reject one symptom observation after owner review, optionally accepting or replacing its canonical symptom. canonical_symptom establishes an owner-approved mapping from this row's raw wording; omit it to preserve existing decisions. Rejecting the evidence pauses outstanding terminology; reconfirming resumes it. Confirmed rows enter the timeline, while only accepted canonical mappings enter canonical symptom aggregates. Rejected rows remain auditable but excluded. Call only when the user's direction is explicit."

  use Anubis.Server.Component, type: :tool, scopes: ["health:log"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  @impl Mcp.Tool
  def name, do: "health.review_symptom"

  @impl Mcp.Tool
  def scopes, do: ["health:log"]

  schema do
    field :id, :integer, required: true
    field :status, :string, required: true, description: "confirmed or rejected."

    field :canonical_symptom, :string,
      required: false,
      description: "Owner-approved canonical symptom for the row's raw label; max 100 bytes."
  end

  @impl true
  def execute(%{id: id, status: status} = params, frame) do
    Mcp.Health.review_symptom(id, status, Mcp.Observation.caller(frame), s(params))
    |> Mcp.Tools.ObservationReply.reply(frame)
  end
end
