defmodule Mcp.Tools.MoodReview do
  @moduledoc "Confirm or reject one mood observation after owner review, optionally accepting canonical mappings for its raw labels. canonical_labels is an object such as {\"world-weary\": \"sadness\"}; keys must name labels already on the row. Omitting mappings preserves existing decisions. Rejecting the evidence pauses outstanding terminology; reconfirming resumes it. Confirmed numeric dimensions enter summaries immediately, while only accepted canonical labels enter label aggregates. Rejected rows remain auditable but excluded. Call only when the user's direction is explicit."

  use Anubis.Server.Component, type: :tool, scopes: ["mood:write"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  @impl Mcp.Tool
  def name, do: "mood.review"

  @impl Mcp.Tool
  def scopes, do: ["mood:write"]

  schema do
    field :id, :integer, required: true
    field :status, :string, required: true, description: "confirmed or rejected."

    field :canonical_labels, :map,
      required: false,
      description: "Owner-approved map of raw labels on this row to canonical labels."
  end

  @impl true
  def execute(%{id: id, status: status} = params, frame) do
    Mcp.Mood.review(id, status, Mcp.Observation.caller(frame), s(params))
    |> Mcp.Tools.ObservationReply.reply(frame)
  end
end
