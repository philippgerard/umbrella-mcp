defmodule Mcp.Tools.HealthGetQuantitySeriesPoints do
  @moduledoc "Page through the stored points of exactly one Apple Health quantity series, identified by a series_ref from health.list_quantity_series. A whole series is never returned at once: each page is bounded and carries an opaque next_cursor that is null on the last page. Every page re-verifies the stored chunk digest and the series point-count and contiguity invariants, so a partially stored or altered series fails closed with series_incomplete or series_integrity_failed rather than returning partial data as if it were whole. A tombstoned or not-yet-complete series returns its header with points_available=false and no points, idempotently on repeat. Points are raw device evidence in the reported unit and are never projected into typed observations, so they do not contribute to any daily aggregate; use health.get_observations for typed measurements. The cursor is bound to the series content hash, so a replaced or revised series invalidates it instead of silently mixing revisions. Raw HealthKit identifiers, provider envelopes, and internal chunk transport records are never returned."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.AppleHealth.QuantitySeriesRead
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_quantity_series_points"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :series_ref, :string,
      required: true,
      description: "Exact opaque series_ref returned by health.list_quantity_series."

    field :limit, :integer,
      required: false,
      description: "Points per page, 1..2000 (default 500)."

    field :cursor, :string,
      required: false,
      description: "Opaque next_cursor from the prior page."
  end

  @impl true
  def execute(params, frame) do
    result = QuantitySeriesRead.points(params.series_ref, Map.drop(params, [:series_ref]))
    {:reply, resolver_response(result), frame}
  end
end
