defmodule Mcp.Tools.InsightsListPatterns do
  @moduledoc """
  List persisted cross-domain pattern candidates newest-first, including their
  machine evidence state (tentative, recurring, robust, weakened), separate owner
  preference (new, following, dismissed), aggregate statistics, provenance, and
  bounded history. Use this after insights_discover_patterns or to inspect the
  weekly scan. Missing observations are never represented as zero, and no raw
  mood text, symptom notes, track names, place labels, or coordinates are stored
  in these candidates. Associations are observational and must not be phrased as
  causal. insights:read is sensitive because it federates health/mood and other
  context summaries.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @evidence_states ~w(tentative recurring robust weakened)
  @owner_preferences ~w(new following dismissed)

  @impl Mcp.Tool
  def name, do: "insights.list_patterns"

  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :evidence_state, :string,
      required: false,
      description: "Optional: tentative | recurring | robust | weakened."

    field :owner_preference, :string,
      required: false,
      description: "Optional: new | following | dismissed."

    field :include_dismissed, :boolean,
      required: false,
      description: "Include owner-dismissed candidates (default false)."

    field :limit, :integer, required: false, description: "Max rows (default 50, max 200)."
  end

  @impl true
  def execute(params, frame) do
    with :ok <-
           validate_filter(
             Map.get(params, :evidence_state),
             @evidence_states,
             "evidence_state"
           ),
         :ok <-
           validate_filter(
             Map.get(params, :owner_preference),
             @owner_preferences,
             "owner_preference"
           ) do
      opts =
        [
          evidence_state: Map.get(params, :evidence_state),
          owner_preference: Map.get(params, :owner_preference),
          include_dismissed: Map.get(params, :include_dismissed, false),
          limit: Map.get(params, :limit, 50)
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      patterns = Mcp.Insights.Patterns.list_candidates(opts)

      result = %{
        "count" => length(patterns),
        "patterns" => patterns,
        "stats" => Mcp.Insights.Patterns.stats()
      }

      {:reply, Response.json(Response.tool(), result), frame}
    else
      {:error, message} -> {:reply, Response.error(Response.tool(), message), frame}
    end
  end

  defp validate_filter(nil, _allowed, _field), do: :ok

  defp validate_filter(value, allowed, field) do
    if value in allowed,
      do: :ok,
      else: {:error, "unknown #{field}: #{value} (one of #{Enum.join(allowed, ", ")})"}
  end
end
