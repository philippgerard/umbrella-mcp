defmodule Mcp.Tools.HealthGetObservations do
  @moduledoc "Page through individual normalized Health measurements for exactly one catalog metric, instead of the aggregated daily verdict returned by health.get_metric_series. Required from/to are inclusive YYYY-MM-DD local dates spanning at most 366 days; optional from_time/to_time are ISO 8601 instants applied as a half-open [from_time, to_time) window on the measurement instant. Pass the returned next_cursor unchanged to get the following page and stop when it is null; a cursor is bound to its exact filter set and is rejected if any filter changes. Pages are ordered by local date, then measurement instant, then a stable tiebreak, so identical timestamps never cause a gap or a duplicate, and rows projected during a traversal are excluded from it. revision_scope defaults to current heads; superseded exposes replaced revisions marked revision_status=superseded and never exposes an accepted-but-unprojected or tombstoned object, so a deleted measurement cannot reappear. Absence of a row means no evidence and never zero, while a stored 0 is a real measurement. connector is the delivery transport and producer is the original producer; results are candidates with provenance and are never ranked, deduplicated, or merged. Apple HRV SDNN (hrv.sdnn) and RMSSD (hrv.rmssd) are separate metrics and never substitute for one another. Raw provider envelopes, external ids, and Apple quantity-series points are never returned; use health.get_quantity_series_points for series evidence."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.Observations
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_observations"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :metric_id, :string,
      required: true,
      description:
        "Exact metric id from health.get_metric_catalog, for example heart_rate.sample."

    field :from, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."
    field :to, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."

    field :from_time, :string,
      required: false,
      description: "Optional ISO 8601 instant; inclusive lower bound on the measurement instant."

    field :to_time, :string,
      required: false,
      description: "Optional ISO 8601 instant; exclusive upper bound on the measurement instant."

    field :revision_scope, :string,
      required: false,
      description: "current (default) for current heads, or superseded for replaced revisions."

    field :limit, :integer,
      required: false,
      description: "Rows per page, 1..200 (default 100)."

    field :cursor, :string,
      required: false,
      description: "Opaque next_cursor from the prior page. Invalid if any filter changed."

    field :connector, :string,
      required: false,
      description: "Exact transport connector slug, for example apple_health or withings."

    field :source_ref, :string,
      required: false,
      description: "Exact opaque source_ref returned by a prior Health result."

    field :producer, :string,
      required: false,
      description: "Exact original producer slug, independent of connector."

    field :device_ref, :string,
      required: false,
      description: "Exact opaque device_ref returned by a prior Health result."

    field :method, :string,
      required: false,
      description: "Exact method allowed for this metric by health.get_metric_catalog."

    field :time_semantics, :string,
      required: false,
      description: "Exact time semantics allowed for this metric by the catalog."
  end

  @impl true
  def execute(params, frame) do
    result =
      Observations.page(
        params.metric_id,
        params.from,
        params.to,
        Map.drop(params, [:metric_id, :from, :to])
      )

    {:reply, resolver_response(result), frame}
  end
end
