defmodule Mcp.Tools.HealthListQuantitySeries do
  @moduledoc "List retained Apple Health quantity-series headers over an inclusive local-date range of at most 366 days, then read their points with health.get_quantity_series_points using the returned series_ref. A series is condensed device evidence for one parent sample; its points are deliberately never expanded into typed observations, so they never appear in health.get_metric_series, health.get_resolved_day, or health.get_observations and never change a daily aggregate. Each row reports series_status, whether the HealthKit type is mapped to a catalog metric_id, the unit, the interval, the expected point count, the chunk count, the whole-series content hash, and source/producer/device provenance. Only series bound to a current source object are individually addressable; still-uploading or otherwise unbound series appear solely as counts in unbound_summary so they are visible without being readable as finished measurements. A tombstoned series keeps its header with points_available=false. Pass the returned next_cursor unchanged for the next page and stop when it is null; the cursor is bound to its filter set. Raw HealthKit identifiers, provider envelopes, and internal chunk transport records are never returned."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.AppleHealth.QuantitySeriesRead
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.list_quantity_series"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."
    field :to, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."

    field :status, :string,
      required: false,
      description: "Restrict to complete or tombstoned series."

    field :limit, :integer, required: false, description: "Rows per page, 1..200 (default 50)."

    field :cursor, :string,
      required: false,
      description: "Opaque next_cursor from the prior page."

    field :connector, :string,
      required: false,
      description: "Exact transport connector slug, for example apple_health."

    field :source_ref, :string,
      required: false,
      description: "Exact opaque source_ref returned by a prior Health result."

    field :producer, :string,
      required: false,
      description: "Exact original producer slug, independent of connector."

    field :device_ref, :string,
      required: false,
      description: "Exact opaque device_ref returned by a prior Health result."
  end

  @impl true
  def execute(params, frame) do
    result = QuantitySeriesRead.list(params.from, params.to, Map.drop(params, [:from, :to]))
    {:reply, resolver_response(result), frame}
  end
end
