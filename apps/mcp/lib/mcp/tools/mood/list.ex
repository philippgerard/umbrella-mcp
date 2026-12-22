defmodule Mcp.Tools.MoodList do
  @moduledoc "List mood observations newest-first, including raw labels, accepted canonical labels, per-label normalization metadata, provenance, and evidence review state. Filter by local-date bounds (YYYY-MM-DD), evidence_kind (reported|observed), review_status (confirmed|unconfirmed|rejected), or labels needing normalization review. Unlike the daily summary, this review-oriented endpoint includes unconfirmed and rejected rows by default."

  use Anubis.Server.Component, type: :tool, scopes: ["mood:read"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [s: 1]

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "mood.list"

  @impl Mcp.Tool
  def scopes, do: ["mood:read"]

  schema do
    field :from, :string, required: false, description: "Earliest local date, YYYY-MM-DD."
    field :to, :string, required: false, description: "Latest local date, YYYY-MM-DD."
    field :evidence_kind, :string, required: false, description: "reported or observed."

    field :review_status, :string,
      required: false,
      description: "confirmed, unconfirmed, or rejected."

    field :needs_normalization, :boolean,
      required: false,
      description:
        "When true, return rows with any pending, paused, proposed, or unmapped label. Background normalization pauses while evidence is rejected."

    field :limit, :integer, required: false, description: "Default 100; max 500."
  end

  @impl true
  def execute(params, frame) do
    rows = Mcp.Mood.list(s(params))
    {:reply, Response.json(Response.tool(), %{"count" => length(rows), "moods" => rows}), frame}
  end
end
