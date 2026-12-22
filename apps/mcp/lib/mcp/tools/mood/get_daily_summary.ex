defmodule Mcp.Tools.MoodGetDailySummary do
  @moduledoc "Summarize confirmed mood entries for one local date (default today), with count/min/max/average for each numeric dimension and frequencies for accepted canonical labels. Proposed or unmapped labels never silently enter label aggregates. Unconfirmed evidence never enters the aggregates; evidence and normalization queue counts are returned separately."

  use Anubis.Server.Component, type: :tool, scopes: ["mood:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "mood.get_daily_summary"

  @impl Mcp.Tool
  def scopes, do: ["mood:read"]

  schema do
    field :date, :string,
      required: false,
      description: "Local date YYYY-MM-DD; defaults to today."
  end

  @impl true
  def execute(params, frame) do
    {:reply, Response.json(Response.tool(), Mcp.Mood.daily_summary(Map.get(params, :date))),
     frame}
  end
end
