defmodule Mcp.Tools.HealthGetSymptomSummary do
  @moduledoc "Summarize confirmed symptom observations for one calendar-valid local date (default today). Accepted canonical symptoms are grouped with present/resolved counts and severity aggregates; confirmed labels still awaiting normalization are returned separately, never silently folded into a type. Unconfirmed evidence never enters either aggregate; evidence and normalization queue counts are returned separately."

  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  import Mcp.Health.ToolUtil, only: [validated_response: 3]

  @impl Mcp.Tool
  def name, do: "health.get_symptom_summary"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :date, :string,
      required: false,
      description: "Calendar-valid local date YYYY-MM-DD; defaults to today."
  end

  @impl true
  def execute(params, frame) do
    response =
      validated_response(:symptom_summary, params, fn params ->
        Mcp.Health.symptom_summary(Map.get(params, :date))
      end)

    {:reply, response, frame}
  end
end
