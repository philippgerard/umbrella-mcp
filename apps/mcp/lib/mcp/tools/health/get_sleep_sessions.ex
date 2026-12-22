defmodule Mcp.Tools.HealthGetSleepSessions do
  @moduledoc "Page through Apple sleep sessions composed from raw HealthKit sleep-analysis samples, over an inclusive local-date range of at most 366 days. These are derived sessions and are reported separately from the provider-composed sessions returned by health.get_sessions, which is unchanged. Samples are grouped strictly by source, producer, and device: two devices that recorded the same night stay two sessions and are never merged, and overlapping sessions from different lineages are marked resolution_state=lineage_conflict so they are never treated as additive. sleep_day is the wake day, the local date of the session end in the capture timezone, and dating_state always says what that date rests on: wake_day when a contributing sample carried a canonical timezone, inferred_from_location when the hourly location timeline covered the wake instant, assumed_home_zone when neither did and the declared home place was assumed, and timezone_unknown when the session could not be dated at all, in which case sleep_day is null. A derived or assumed date is never reported as an evidenced one, and assumed_home_zone in particular is a guess that is wrong exactly for a night spent in another zone; filter on dating_state to restrict a read to the basis you trust. Durations are elapsed instants and therefore correct across daylight-saving changes. Apple documents that stage samples overlap the in-bed sample but not each other and that a stage partition need not reach the start or end of an in-bed interval, so coverage_state=anchored_partial is an expected outcome, not an error. Overlapping anchors, overlapping stages, and unknown categories suppress the derived durations, which are then null and must never be read as zero. completeness describes only how well the stage partition covers this session's evidence, never whether the night itself was fully recorded: complete means known stages tile the in-bed anchor without gaps, partial means they do not, and unknown means the evidence contradicts itself. This projector emits no sleep metric, so these sessions do not appear in health.get_metric_series or health.get_resolved_day and cannot double count against WHOOP or Withings sleep. Pass the returned next_cursor unchanged for the next page and stop when it is null."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.AppleHealth.SleepRead
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_sleep_sessions"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."
    field :to, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."

    field :coverage_state, :string,
      required: false,
      description: "anchored_full, anchored_partial, stages_only, or unknown."

    field :dating_state, :string,
      required: false,
      description:
        "Restrict to one dating basis: wake_day, inferred_from_location, assumed_home_zone, or timezone_unknown. Use it to exclude derived or assumed dates without changing what is stored."

    field :limit, :integer,
      required: false,
      description: "Sessions per page, 1..200 (default 50)."

    field :cursor, :string,
      required: false,
      description: "Opaque next_cursor from the prior page."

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
    result = SleepRead.page(params.from, params.to, Map.drop(params, [:from, :to]))
    {:reply, resolver_response(result), frame}
  end
end
