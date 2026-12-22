# Core health tools. Scope split: health:read (gets/summary/list/health_check)
# vs health:write (upserts + adds/updates + deletes; deletes are dry-run unless
# confirm:true).
# The Whoop/Withings adapter diagnostics + sync tools live in
# health_whoop_tools.ex / health_withings_tools.ex. Not ported from the earlier
# TypeScript server: the TSV/field-projection token layer (lean raw/null strip
# is kept).

defmodule Mcp.Health.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response
  alias Mcp.Health.ToolParams

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)

  def write_response({:error, :provider_managed_source}),
    do:
      Response.error(
        Response.tool(),
        "provider_managed_source: WHOOP and Withings compatibility rows are read-only; use provider sync"
      )

  def write_response({:error, :invalid_biometric_source}),
    do:
      Response.error(
        Response.tool(),
        "invalid_biometric_source: source must be 1..80 bytes, start with a lower-case letter or digit, and use only lower-case letters, digits, underscore, period, colon, or hyphen"
      )

  def write_response(result), do: Response.json(Response.tool(), result)

  def validated_response(profile, params, read) when is_function(read, 1) do
    case ToolParams.validate(profile, params) do
      {:ok, params} -> Response.json(Response.tool(), read.(params))
      {:error, message} -> Response.error(Response.tool(), message)
    end
  end

  def resolver_response({:ok, result}), do: Response.json(Response.tool(), result)

  def resolver_response({:error, reason}) when is_binary(reason),
    do: Response.error(Response.tool(), reason)

  def view(params, key) do
    %{
      key: key,
      include_raw: Map.get(params, :include_raw, false),
      drop_nulls: Map.get(params, :drop_nulls, true),
      fields: Map.get(params, :fields)
    }
  end
end

# ── provider-neutral projected evidence ──────────────────────────────────────

defmodule Mcp.Tools.HealthGetMetricCatalog do
  @moduledoc "List the closed provider-neutral Health metric and namespaced assessment catalog. Use these ids, units, methods, and time semantics before calling health.get_metric_series or interpreting health.get_resolved_day. This catalog describes typed projected evidence; it does not enumerate raw provider fields or Apple Health quantity-series points."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Anubis.Server.Response
  alias Mcp.Health.Resolver

  @impl Mcp.Tool
  def name, do: "health.get_metric_catalog"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    result = %{
      "metrics" => Resolver.list_metrics(),
      "assessments" => Resolver.list_assessments()
    }

    {:reply, Response.json(Response.tool(), result), frame}
  end
end

defmodule Mcp.Tools.HealthGetMetricSeries do
  @moduledoc "Resolve one catalog metric across an inclusive local-date range of at most 366 days. Each day is explicitly selected, missing, or conflict; zero is a real value, not missing, and completeness remains attached. Selection occurs only when exact filters leave one candidate—there is no global provider ranking or fuzzy deduplication. connector is the transport source while producer is the original producer. When a provider syncs directly and its app also mirrors the same measurement into Apple Health, both appear and the day is a conflict rather than a sum; conflict_reason is mirrored_origin once that mirror pair is a declared one. prefer_direct_origin lets the direct record win that specific pair and returns the mirror under suppressed_candidates instead of discarding it; this installation applies it by default, and passing false restores the raw conflict. An Apple Watch measurement has no direct counterpart and is never suppressed. Results contain only the current versioned daily projection, never raw Apple Health quantity-series points; accepted intake evidence that is unprojected or intentionally evidence-only can therefore be absent. A fail-closed result_too_large error requires a narrower range or exact source filters."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.Resolver
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_metric_series"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :metric_id, :string,
      required: true,
      description: "Exact id from health.get_metric_catalog, for example hrv.sdnn."

    field :from, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."
    field :to, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."

    field :connector, :string,
      required: false,
      description: "Exact transport connector slug, for example apple_health or garmin."

    field :source_ref, :string,
      required: false,
      description: "Exact opaque source_ref returned by a prior resolver result."

    field :producer, :string,
      required: false,
      description: "Exact original producer slug, independent of connector."

    field :device_ref, :string,
      required: false,
      description: "Exact opaque device_ref returned by a prior resolver result."

    field :method, :string,
      required: false,
      description: "Exact method allowed for this metric by health.get_metric_catalog."

    field :time_semantics, :string,
      required: false,
      description: "Exact time semantics allowed for this metric by the catalog."

    field :prefer_direct_origin, :boolean,
      required: false,
      description:
        "Prefer a provider's direct record over the same provider mirrored through Apple Health. Omit to use this installation's configured default, which is currently on; pass false to opt out and see the raw mirrored_origin conflict instead. Only applies to declared mirror pairs; the mirror is returned in suppressed_candidates, never dropped silently."
  end

  @impl true
  def execute(params, frame) do
    result =
      Resolver.series(
        params.metric_id,
        params.from,
        params.to,
        Map.drop(params, [:metric_id, :from, :to])
      )

    {:reply, resolver_response(result), frame}
  end
end

defmodule Mcp.Tools.HealthGetResolvedDay do
  @moduledoc "Resolve all catalog metrics and namespaced provider assessments plus projected sleep/workout sessions for one local date. Every catalog value remains selected, missing, or conflict and carries completeness/provenance; no provider ranking or fuzzy deduplication is applied. connector identifies transport and producer identifies the original producer. A provider that syncs directly and also mirrors into Apple Health yields a mirrored_origin conflict rather than a sum; prefer_direct_origin lets the direct record win that pair and returns the mirror under suppressed_candidates. This installation applies that preference by default, and passing false restores the raw conflict. An Apple Watch measurement is never suppressed. The optional time_semantics filter applies across returned projected families. Raw Apple Health quantity-series and raw sleep evidence are not expanded, so accepted evidence-only records may be absent. A fail-closed result_too_large error requires exact source filters."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.Resolver
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_resolved_day"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :date, :string, required: true, description: "Calendar-valid YYYY-MM-DD."

    field :connector, :string,
      required: false,
      description: "Exact transport connector slug, for example apple_health or garmin."

    field :source_ref, :string,
      required: false,
      description: "Exact opaque source_ref returned by a prior resolver result."

    field :producer, :string,
      required: false,
      description: "Exact original producer slug, independent of connector."

    field :device_ref, :string,
      required: false,
      description: "Exact opaque device_ref returned by a prior resolver result."

    field :time_semantics, :string,
      required: false,
      description: "Exact catalog time semantics used to filter all projected families."

    field :prefer_direct_origin, :boolean,
      required: false,
      description:
        "Prefer a provider's direct record over the same provider mirrored through Apple Health. Omit to use this installation's configured default, which is currently on; pass false to opt out and see the raw mirrored_origin conflict instead. Only applies to declared mirror pairs; the mirror is returned in suppressed_candidates, never dropped silently."
  end

  @impl true
  def execute(params, frame) do
    result = Resolver.day(params.date, Map.drop(params, [:date]))
    {:reply, resolver_response(result), frame}
  end
end

defmodule Mcp.Tools.HealthGetSessions do
  @moduledoc "List current projected sleep and workout sessions across an inclusive local-date range of at most 366 days, including controlled canonical/provider labels, segments, wake-day or session time semantics, completeness, opaque evidence/device references, and source lineage. connector is the transport source while producer is the original producer. Raw Apple Health sleep samples are not composed here and raw quantity series are never expanded. Results are never fuzzy-deduplicated; same-origin claims remain explicit. A fail-closed result_too_large error requires a narrower range or exact source filters."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.Resolver
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_sessions"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."
    field :to, :string, required: true, description: "Calendar-valid YYYY-MM-DD, inclusive."

    field :connector, :string,
      required: false,
      description: "Exact transport connector slug, for example apple_health or garmin."

    field :source_ref, :string,
      required: false,
      description: "Exact opaque source_ref returned by a prior resolver result."

    field :producer, :string,
      required: false,
      description: "Exact original producer slug, independent of connector."

    field :device_ref, :string,
      required: false,
      description: "Exact opaque device_ref returned by a prior resolver result."

    field :time_semantics, :string,
      required: false,
      description: "calendar_day, sleep_day, session, or physiological_cycle."
  end

  @impl true
  def execute(params, frame) do
    result = Resolver.sessions(params.from, params.to, Map.drop(params, [:from, :to]))
    {:reply, resolver_response(result), frame}
  end
end

# ── activity_events ───────────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthUpsertActivity do
  @moduledoc "Insert or update one activity/workout event; writes to the health DB. Idempotent on (source, source_event_id) — re-sending the same pair updates that row in place; local_date is derived from started_at in LOCAL_TZ when omitted. WHOOP and Withings source namespaces are provider-managed and read-only here. Returns {id, operation: inserted|updated, local_date}."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.upsert_activity"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :source, :string, required: true
    field :source_event_id, :string, required: true
    field :started_at, :string, required: true, description: "ISO 8601 UTC."
    field :ended_at, :string, required: true, description: "ISO 8601 UTC."
    field :local_date, :string, required: false, description: "YYYY-MM-DD (computed if omitted)."

    field :activity_kind, :string,
      required: true,
      description: "strength|cardio_steady|cardio_intense|hiit|mobility|walking|other"

    field :active_kcal, {:either, {:float, :integer}},
      required: false,
      description: "Active energy burned during the event, kcal."

    field :intensity, {:either, {:float, :integer}},
      required: false,
      description: "Relative intensity, 0..1."

    field :raw_payload, :map, required: false
  end

  @impl true
  def execute(p, frame),
    do: {:reply, write_response(Mcp.Health.upsert_activity(s(p))), frame}
end

defmodule Mcp.Tools.HealthGetActivityEvents do
  @moduledoc "List raw activity_events newest-first, filtered by date range (from/to bound local_date as calendar-valid YYYY-MM-DD, each defaulting to today), kind, and/or source. Explicit limits must be from 1 to 1000 and from must not be after to. For one day's aggregated by-kind totals use health.get_daily_summary instead."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.get_activity_events"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: false, description: "Calendar-valid YYYY-MM-DD."

    field :to, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD; must be on or after from."

    field :kind, :string, required: false
    field :source, :string, required: false

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :include_raw, :boolean,
      required: false,
      description: "Include the bulky raw_payload blob (default false)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:activity_events, p, fn p ->
        Mcp.Health.shape_list(Mcp.Health.get_activity_events(s(p)), view(p, "rows"))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthDeleteActivity do
  @moduledoc "Delete one activity_event by id; permanent. MUTATES only when confirm:true; otherwise a dry-run that echoes the target row (deleted:false). WHOOP and Withings compatibility rows are provider-managed and cannot be deleted here. Returns not_found for an unknown id."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_activity"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do: {:reply, del(Mcp.Health.delete_activity(id, Map.get(p, :confirm, false)), id), frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")

  defp del({:error, :provider_managed_source}, _id),
    do: Response.error(Response.tool(), "provider_managed_source: delete through provider sync")
end

# ── biometric_daily ───────────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthUpsertBiometricDaily do
  @moduledoc "Insert or update the daily biometric/recovery row (recovery, HRV, RHR, sleep, strain) for one (source, local_date); writes to the health DB. Source is preserved exactly and must be a 1..80-byte lower-case ASCII slug that starts with a letter or digit and then uses only letters, digits, underscore, period, colon, or hyphen. Idempotent: source_event_id defaults to <source>-daily-<local_date>, so re-sending the same source+date updates in place. WHOOP and Withings source namespaces are provider-managed and read-only here. Returns {id, operation: inserted|updated}."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.upsert_biometric_daily"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :source, :string,
      required: true,
      description:
        "Exact 1..80-byte lower-case source slug starting with a letter or digit and then using letters, digits, underscore, period, colon, or hyphen."

    field :source_event_id, :string, required: false
    field :local_date, :string, required: true, description: "YYYY-MM-DD"
    field :recovery_score, :integer, required: false, description: "0..100"
    field :hrv_rmssd_ms, {:either, {:float, :integer}}, required: false
    field :rhr_bpm, {:either, {:float, :integer}}, required: false
    field :sleep_minutes, :integer, required: false
    field :sleep_efficiency, {:either, {:float, :integer}}, required: false, description: "0..1"

    field :strain, {:either, {:float, :integer}},
      required: false,
      description: "Whoop-style exertion/strain score (typically 0..21)."

    field :raw_payload, :map, required: false
  end

  @impl true
  def execute(p, frame),
    do: {:reply, write_response(Mcp.Health.upsert_biometric_daily(s(p))), frame}
end

defmodule Mcp.Tools.HealthGetBiometricDaily do
  @moduledoc "List biometric_daily rows newest-first, filtered by date range (from/to bound local_date as calendar-valid YYYY-MM-DD, each defaulting to today) and optionally source. Explicit limits must be from 1 to 1000 and from must not be after to. Rows are wake-day dated: the row on date D carries the recovery/HRV/sleep for the night that ENDED on the morning of D, plus the strain/kcal of that waking day — last night's sleep is under today, not yesterday."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.get_biometric_daily"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: false, description: "Calendar-valid YYYY-MM-DD."

    field :to, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD; must be on or after from."

    field :source, :string, required: false

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :include_raw, :boolean,
      required: false,
      description: "Include the bulky raw_payload blob (default false)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:biometric_daily, p, fn p ->
        Mcp.Health.shape_list(Mcp.Health.get_biometric_daily(s(p)), view(p, "rows"))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthDeleteBiometricDaily do
  @moduledoc "Delete one biometric_daily row by id; permanent. MUTATES only when confirm:true; otherwise a dry-run that echoes the target row (deleted:false). WHOOP and Withings compatibility rows are provider-managed and cannot be deleted here. Returns not_found for an unknown id."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_biometric_daily"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do:
      {:reply, del(Mcp.Health.delete_biometric_daily(id, Map.get(p, :confirm, false)), id), frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")

  defp del({:error, :provider_managed_source}, _id),
    do: Response.error(Response.tool(), "provider_managed_source: delete through provider sync")
end

# ── body_composition ──────────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthUpsertBodyComposition do
  @moduledoc "Insert or update one body-composition measurement (weight, body-fat %, and mass breakdowns); writes to the health DB. Idempotent on (source, source_event_id); local_date is derived from measured_at in LOCAL_TZ when omitted. WHOOP and Withings source namespaces are provider-managed and read-only here. Returns {id, operation: inserted|updated}."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.upsert_body_composition"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :source, :string, required: true
    field :source_event_id, :string, required: true
    field :measured_at, :string, required: true, description: "ISO 8601 UTC."
    field :local_date, :string, required: false
    field :weight_kg, {:either, {:float, :integer}}, required: false
    field :body_fat_pct, {:either, {:float, :integer}}, required: false
    field :fat_free_mass_kg, {:either, {:float, :integer}}, required: false
    field :fat_mass_kg, {:either, {:float, :integer}}, required: false
    field :muscle_mass_kg, {:either, {:float, :integer}}, required: false
    field :bone_mass_kg, {:either, {:float, :integer}}, required: false
    field :hydration_kg, {:either, {:float, :integer}}, required: false
    field :raw_payload, :map, required: false
  end

  @impl true
  def execute(p, frame),
    do: {:reply, write_response(Mcp.Health.upsert_body_composition(s(p))), frame}
end

defmodule Mcp.Tools.HealthGetBodyComposition do
  @moduledoc "List body_composition rows newest-first, optionally filtered by source or date range (from/to bound local_date as calendar-valid YYYY-MM-DD); with no date bounds it returns all rows up to limit. Explicit limits must be from 1 to 1000 and from must not be after to. Pass latest:true to select only the single most recent measurement without applying date bounds or limit to the query; any supplied bounds and limit are still validated."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.get_body_composition"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: false, description: "Calendar-valid YYYY-MM-DD."

    field :to, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD; must be on or after from."

    field :source, :string, required: false

    field :latest, :boolean,
      required: false,
      description:
        "If true, return only the single most recent measurement without applying from/to; supplied bounds and limit must still be valid."

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :include_raw, :boolean,
      required: false,
      description: "Include the bulky raw_payload blob (default false)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:body_composition, p, fn p ->
        Mcp.Health.shape_list(Mcp.Health.get_body_composition(s(p)), view(p, "rows"))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthDeleteBodyComposition do
  @moduledoc "Delete one body_composition row by id; permanent. MUTATES only when confirm:true; otherwise a dry-run that echoes the target row (deleted:false). WHOOP and Withings compatibility rows are provider-managed and cannot be deleted here. Returns not_found for an unknown id."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_body_composition"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do:
      {:reply, del(Mcp.Health.delete_body_composition(id, Map.get(p, :confirm, false)), id),
       frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")

  defp del({:error, :provider_managed_source}, _id),
    do: Response.error(Response.tool(), "provider_managed_source: delete through provider sync")
end

# ── vital_measurements ────────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthUpsertVitalMeasurement do
  @moduledoc "Insert or update one vital-sign measurement; writes to the health DB. Idempotent on (source, source_event_id); local_date is derived from measured_at in LOCAL_TZ when omitted. Use a typed kind with its matching column (e.g. blood_pressure -> systolic/diastolic_mmhg, spo2 -> spo2_pct); for anything unmodeled use kind='other' with generic value/unit/notes. WHOOP and Withings source namespaces are provider-managed and read-only here. Returns {id, operation: inserted|updated}."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.upsert_vital_measurement"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :source, :string, required: true
    field :source_event_id, :string, required: true
    field :measured_at, :string, required: true, description: "ISO 8601 UTC."
    field :local_date, :string, required: false

    field :kind, :string,
      required: true,
      description:
        "blood_pressure|body_temperature|skin_temperature|spo2|heart_rate_spot|glucose|other"

    field :systolic_mmhg, {:either, {:float, :integer}}, required: false
    field :diastolic_mmhg, {:either, {:float, :integer}}, required: false
    field :pulse_rate_bpm, {:either, {:float, :integer}}, required: false
    field :temperature_c, {:either, {:float, :integer}}, required: false
    field :spo2_pct, {:either, {:float, :integer}}, required: false
    field :heart_rate_bpm, {:either, {:float, :integer}}, required: false
    field :glucose_mg_dl, {:either, {:float, :integer}}, required: false

    field :value, {:either, {:float, :integer}},
      required: false,
      description:
        "Generic numeric value for kind='other'; typed kinds use their dedicated *_mmhg/_c/_pct/_bpm/_mg_dl columns instead."

    field :unit, :string,
      required: false,
      description: "Unit for the generic value (e.g. mmol/L), used with kind='other'."

    field :notes, :string, required: false
    field :raw_payload, :map, required: false
  end

  @impl true
  def execute(p, frame),
    do: {:reply, write_response(Mcp.Health.upsert_vital_measurement(s(p))), frame}
end

defmodule Mcp.Tools.HealthGetVitalMeasurements do
  @moduledoc "List vital_measurements newest-first, filtered by date range (from/to bound local_date as calendar-valid YYYY-MM-DD; no default — omit both to return all), kind, and/or source. Explicit limits must be from 1 to 1000 and from must not be after to."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.get_vital_measurements"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string, required: false, description: "Calendar-valid YYYY-MM-DD."

    field :to, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD; must be on or after from."

    field :kind, :string, required: false
    field :source, :string, required: false

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :include_raw, :boolean,
      required: false,
      description: "Include the bulky raw_payload blob (default false)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:vital_measurements, p, fn p ->
        Mcp.Health.shape_list(Mcp.Health.get_vital_measurements(s(p)), view(p, "rows"))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthDeleteVitalMeasurement do
  @moduledoc "Delete one vital_measurement row by id; permanent. MUTATES only when confirm:true; otherwise a dry-run that echoes the target row (deleted:false). WHOOP and Withings compatibility rows are provider-managed and cannot be deleted here. Returns not_found for an unknown id."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_vital_measurement"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do:
      {:reply, del(Mcp.Health.delete_vital_measurement(id, Map.get(p, :confirm, false)), id),
       frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")

  defp del({:error, :provider_managed_source}, _id),
    do: Response.error(Response.tool(), "provider_managed_source: delete through provider sync")
end

# ── blood panels / markers ────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthUpsertBloodPanel do
  @moduledoc "Atomically insert/update a blood panel AND replace ALL of its markers in one transaction; writes to the health DB. Markers omitted from this call are deleted, so always send the full marker set. Idempotent on (source, source_event_id). Returns {panel_id, operation, markers_count, flagged}, where flagged lists markers whose flag is set and not 'normal'."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.upsert_blood_panel"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :source, :string, required: true
    field :source_event_id, :string, required: true
    field :sampled_at, :string, required: false, description: "ISO 8601 UTC."
    field :lab, :string, required: false
    field :panel_name, :string, required: false
    field :notes, :string, required: false
    field :raw_payload, :map, required: false

    field :markers, {:list, :map},
      required: true,
      description:
        "Each: {marker, value|value_text, comparator?, unit?, reference_low/high?, optimal_low/high?, flag?}."
  end

  @impl true
  def execute(p, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Health.upsert_blood_panel(s(p))), frame}
end

defmodule Mcp.Tools.HealthGetBloodPanels do
  @moduledoc "List blood panels newest-first, filtered by sampled_at bounds given as a calendar-valid YYYY-MM-DD or ISO 8601 timestamp with an offset, and/or source. A date-only bound covers the full stated UTC day; from must not be after to. Explicit limits must be from 1 to 500. Pass with_markers:true to inline each panel's markers; to trend a single marker across panels use health.get_blood_markers instead."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.get_blood_panels"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD or ISO 8601 timestamp with an offset."

    field :to, :string,
      required: false,
      description:
        "Calendar-valid YYYY-MM-DD or ISO 8601 timestamp with an offset; must be on or after from."

    field :source, :string, required: false

    field :with_markers, :boolean,
      required: false,
      description: "If true, inline each panel's markers array (default false)."

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :include_raw, :boolean,
      required: false,
      description: "Include the bulky raw_payload blob (default false)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 500 (default 100)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:blood_panels, p, fn p ->
        Mcp.Health.shape_list(Mcp.Health.get_blood_panels(s(p)), view(p, "panels"))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthGetBloodMarkers do
  @moduledoc "List blood-marker results over time, each joined to its panel metadata (sampled_at, lab, panel_name, source). sampled_at bounds accept a calendar-valid YYYY-MM-DD or ISO 8601 timestamp with an offset; a date-only bound covers the full stated UTC day and from must not be after to. Explicit limits must be from 1 to 1000. Pass marker to trend one marker (sorted oldest-first); omit it to list every marker (newest-first). Call health.list_markers first to get exact marker names."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.get_blood_markers"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :marker, :string,
      required: false,
      description:
        "Marker name to trend, e.g. ldl, hba1c; omit to return all markers. Use health.list_markers for exact names."

    field :from, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD or ISO 8601 timestamp with an offset."

    field :to, :string,
      required: false,
      description:
        "Calendar-valid YYYY-MM-DD or ISO 8601 timestamp with an offset; must be on or after from."

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :include_raw, :boolean,
      required: false,
      description: "Include the bulky raw_payload blob (default false)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:blood_markers, p, fn p ->
        Mcp.Health.shape_list(Mcp.Health.get_blood_markers(s(p)), view(p, "rows"))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthListMarkers do
  @moduledoc "List the distinct blood-marker names actually stored, with per-marker result counts (most frequent first). Use this to discover the exact marker vocabulary before querying health.get_blood_markers or naming markers in an upsert."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.list_markers"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_p, frame),
    do: {:reply, Response.json(Response.tool(), %{"markers" => Mcp.Health.list_markers()}), frame}
end

defmodule Mcp.Tools.HealthDeleteBloodPanel do
  @moduledoc "Delete one blood_panel and cascade-delete its markers, by id; permanent. MUTATES only when confirm:true (returns deleted:true + markers_deleted); otherwise a dry-run echoing the panel row + markers_count. Returns not_found for an unknown id."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_blood_panel"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do: {:reply, del(Mcp.Health.delete_blood_panel(id, Map.get(p, :confirm, false)), id), frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")
end

# ── summary / diagnostics ─────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthGetDailySummary do
  @moduledoc "Aggregate one local day's activity (total active_kcal, event count, per-kind minutes/active_kcal) plus that day's latest biometric row, for a calendar-valid date (defaults to today in LOCAL_TZ). This is the stable summary contract foodlog reads; the response's 'missing' array flags whether activity and/or biometric data is absent. Biometric rows are wake-day dated: today's row describes the night that ended this morning (recovery/HRV/sleep) and the strain accrued today."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil, only: [validated_response: 3]
  @impl Mcp.Tool
  def name, do: "health.get_daily_summary"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :date, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD (defaults to today in LOCAL_TZ)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:daily_summary, p, fn p ->
        Mcp.Health.daily_summary(Map.get(p, :date))
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthListSources do
  @moduledoc "Diagnostic: per-source row counts for the activity_events and biometric_daily tables (which source has logged how much)."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.list_sources"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_p, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Health.list_sources()), frame}
end

defmodule Mcp.Tools.HealthHealthCheck do
  @moduledoc "Health context liveness: table count + local timezone."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.health_check"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_p, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Health.health_check()), frame}
end

# ── unified weight series (health body_composition ⊕ foodlog weigh-ins) ────────

defmodule Mcp.Tools.HealthWeightSeries do
  @moduledoc "The canonical weight series, newest-first, MERGING both weight stores: health body_composition (device + manual; Withings scale etc.) and foodlog manual weigh-ins. Deduped per day with the health store preferred; each point carries `origin` (health|foodlog) and `source`. Date bounds must be calendar-valid YYYY-MM-DD with from not after to; explicit limits must be from 1 to 366 (default 90). Read-only; the two stores are not physically merged. Use this for \"what's my weight trend\" instead of the per-store reads (health.get_body_composition / foodlog get_weight_history)."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil, only: [validated_response: 3]
  @impl Mcp.Tool
  def name, do: "health.weight_series"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :from, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD lower bound (local_date)."

    field :to, :string,
      required: false,
      description: "Calendar-valid YYYY-MM-DD upper bound (local_date); must be on or after from."

    field :limit, :integer,
      required: false,
      description: "Max merged days from 1 to 366 (default 90; a leap-year window is 366 days)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:weight_series, p, fn p ->
        opts = Map.new(p, fn {k, v} -> {to_string(k), v} end)
        Mcp.Body.weight_series(opts)
      end)

    {:reply, response, frame}
  end
end

# ── regimen: medications ──────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthAddMedication do
  @moduledoc "Add one medication to the current regimen as an atomic row in the health DB (not a zettel note). name is required and is the IDENTITY KEY across episodes — use the most specific variant ('Magnesium Glycinate', never just 'Magnesium') so different forms stay separately trackable and correlatable. When the internal LLM gateway is configured the stored name is normalized: dose/package words stripped, canonical casing, and a brand alias or respelling of an already-tracked item adopts that item's exact name so episodes chain (your original spelling then comes back under 'given'). Adding a name that is already ACTIVE is rejected with the existing id — update that row instead — unless allow_duplicate:true; the response's 'similar' array surfaces near-matches (e.g. other magnesium forms): reuse an existing exact name when restarting the SAME variant, keep a distinct name for a different one. dose+dose_unit, form, schedule (free text, e.g. '1-0-1'), reason, and notes are optional; started_on defaults to today in LOCAL_TZ; pass ended_on only to backfill an already-completed episode; restarting after a real gap = a NEW row (same name). For supplements use health.add_supplement. Returns {id, operation, name, given?, similar?}."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.add_medication"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :name, :string, required: true

    field :dose, {:either, {:float, :integer}},
      required: false,
      description: "Numeric dose per intake, e.g. 500."

    field :dose_unit, :string, required: false, description: "mg, ug, g, ml, IU, drops, ..."

    field :form, :string,
      required: false,
      description: "tablet, capsule, powder, liquid, injection, ..."

    field :schedule, :string,
      required: false,
      description: "Free-text schedule, e.g. '1-0-1' or '2x daily with meals'."

    field :reason, :string, required: false, description: "Why it is taken."

    field :started_on, :string,
      required: false,
      description: "YYYY-MM-DD (defaults to today in LOCAL_TZ)."

    field :ended_on, :string,
      required: false,
      description: "YYYY-MM-DD; only for backfilling an already-completed episode."

    field :notes, :string, required: false

    field :allow_duplicate, :boolean,
      required: false,
      description:
        "Insert even though the same normalized name is already active (deliberate concurrent duplicate); default false."
  end

  @impl true
  def execute(p, frame),
    do: {:reply, added(Mcp.Health.add_regimen_item("medication", s(p))), frame}

  defp added(%{} = r), do: Response.json(Response.tool(), r)

  defp added({:error, {:duplicate_active, row}}),
    do:
      Response.error(
        Response.tool(),
        "duplicate_active: '#{row["name"]}' is already active as id=#{row["id"]} — update that row instead, or pass allow_duplicate:true for a deliberate concurrent item"
      )
end

defmodule Mcp.Tools.HealthListMedications do
  @moduledoc "List medication regimen rows, active first then by name; active-only by default (a row is active while ended_on is null) — pass include_ended:true for full history. Limit must be from 1 to 1000. For supplements use health.list_supplements."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.list_medications"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :include_ended, :boolean,
      required: false,
      description: "Include stopped items (ended_on set); default false."

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:medications, p, fn p ->
        Mcp.Health.shape_list(
          Mcp.Health.list_regimen_items("medication", s(p)),
          view(p, "items")
        )
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthUpdateMedication do
  @moduledoc "Partially update one medication by id: only the fields you pass are written. Stop a medication by setting ended_on (YYYY-MM-DD) — that keeps history (prefer it over delete). ended_on:'' ERASES the stop date: use it only to undo a mistaken stop, never to restart after a real gap — restart via health.add_medication with a new row so the gap stays in history. Kind-pinned: a supplement id returns not_found. Returns the full updated row."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.update_medication"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :name, :string, required: false
    field :dose, {:either, {:float, :integer}}, required: false
    field :dose_unit, :string, required: false
    field :form, :string, required: false
    field :schedule, :string, required: false
    field :reason, :string, required: false
    field :started_on, :string, required: false, description: "YYYY-MM-DD"

    field :ended_on, :string,
      required: false,
      description:
        "YYYY-MM-DD to stop; '' only to undo a mistaken stop (restart-after-gap = a new add row)."

    field :notes, :string, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    fields = p |> s() |> Map.delete("id")
    {:reply, upd(Mcp.Health.update_regimen_item(id, "medication", fields), id), frame}
  end

  defp upd({:ok, row}, _), do: Response.json(Response.tool(), row)
  defp upd({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")

  defp upd({:error, :no_fields}, _),
    do: Response.error(Response.tool(), "no_fields: provide at least one field to update")
end

defmodule Mcp.Tools.HealthDeleteMedication do
  @moduledoc "Delete one medication row by id; permanent — prefer stopping it via health.update_medication with ended_on so history is kept. MUTATES only when confirm:true; otherwise a dry-run that echoes the target row. Kind-pinned: a supplement id returns not_found."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_medication"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do:
      {:reply,
       del(Mcp.Health.delete_regimen_item(id, "medication", Map.get(p, :confirm, false)), id),
       frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")
end

# ── regimen: supplements ──────────────────────────────────────────────────────

defmodule Mcp.Tools.HealthAddSupplement do
  @moduledoc "Add one supplement to the current regimen as an atomic row in the health DB (not a zettel note). name is required and is the IDENTITY KEY across episodes — use the most specific variant ('Magnesium Glycinate', never just 'Magnesium') so different forms stay separately trackable and correlatable. When the internal LLM gateway is configured the stored name is normalized: dose/package words stripped, canonical casing, and a brand alias or respelling of an already-tracked item adopts that item's exact name so episodes chain (your original spelling then comes back under 'given'). Adding a name that is already ACTIVE is rejected with the existing id — update that row instead — unless allow_duplicate:true; the response's 'similar' array surfaces near-matches (e.g. other magnesium forms): reuse an existing exact name when restarting the SAME variant, keep a distinct name for a different one. dose+dose_unit, form, schedule (free text, e.g. '1-0-1'), reason, and notes are optional; started_on defaults to today in LOCAL_TZ; pass ended_on only to backfill an already-completed episode; restarting after a real gap = a NEW row (same name). For prescription medications use health.add_medication. Returns {id, operation, name, given?, similar?}."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.add_supplement"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :name, :string, required: true

    field :dose, {:either, {:float, :integer}},
      required: false,
      description: "Numeric dose per intake, e.g. 2000."

    field :dose_unit, :string, required: false, description: "mg, ug, g, ml, IU, drops, ..."
    field :form, :string, required: false, description: "tablet, capsule, powder, liquid, ..."

    field :schedule, :string,
      required: false,
      description: "Free-text schedule, e.g. '1-0-1' or 'mornings with fat'."

    field :reason, :string, required: false, description: "Why it is taken."

    field :started_on, :string,
      required: false,
      description: "YYYY-MM-DD (defaults to today in LOCAL_TZ)."

    field :ended_on, :string,
      required: false,
      description: "YYYY-MM-DD; only for backfilling an already-completed episode."

    field :notes, :string, required: false

    field :allow_duplicate, :boolean,
      required: false,
      description:
        "Insert even though the same normalized name is already active (deliberate concurrent duplicate); default false."
  end

  @impl true
  def execute(p, frame),
    do: {:reply, added(Mcp.Health.add_regimen_item("supplement", s(p))), frame}

  defp added(%{} = r), do: Response.json(Response.tool(), r)

  defp added({:error, {:duplicate_active, row}}),
    do:
      Response.error(
        Response.tool(),
        "duplicate_active: '#{row["name"]}' is already active as id=#{row["id"]} — update that row instead, or pass allow_duplicate:true for a deliberate concurrent item"
      )
end

defmodule Mcp.Tools.HealthListSupplements do
  @moduledoc "List supplement regimen rows, active first then by name; active-only by default (a row is active while ended_on is null) — pass include_ended:true for full history. Limit must be from 1 to 1000. For prescription medications use health.list_medications."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.list_supplements"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :include_ended, :boolean,
      required: false,
      description: "Include stopped items (ended_on set); default false."

    field :fields, {:list, :string},
      required: false,
      description: "Project rows to these columns (id always kept)."

    field :drop_nulls, :boolean,
      required: false,
      description: "Drop null/empty fields (default true)."

    field :limit, :integer,
      required: false,
      description: "Max rows from 1 to 1000 (default 200)."
  end

  @impl true
  def execute(p, frame) do
    response =
      validated_response(:supplements, p, fn p ->
        Mcp.Health.shape_list(
          Mcp.Health.list_regimen_items("supplement", s(p)),
          view(p, "items")
        )
      end)

    {:reply, response, frame}
  end
end

defmodule Mcp.Tools.HealthUpdateSupplement do
  @moduledoc "Partially update one supplement by id: only the fields you pass are written. Stop a supplement by setting ended_on (YYYY-MM-DD) — that keeps history (prefer it over delete). ended_on:'' ERASES the stop date: use it only to undo a mistaken stop, never to restart after a real gap — restart via health.add_supplement with a new row so the gap stays in history. Kind-pinned: a medication id returns not_found. Returns the full updated row."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  import Mcp.Health.ToolUtil
  @impl Mcp.Tool
  def name, do: "health.update_supplement"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :name, :string, required: false
    field :dose, {:either, {:float, :integer}}, required: false
    field :dose_unit, :string, required: false
    field :form, :string, required: false
    field :schedule, :string, required: false
    field :reason, :string, required: false
    field :started_on, :string, required: false, description: "YYYY-MM-DD"

    field :ended_on, :string,
      required: false,
      description:
        "YYYY-MM-DD to stop; '' only to undo a mistaken stop (restart-after-gap = a new add row)."

    field :notes, :string, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    fields = p |> s() |> Map.delete("id")
    {:reply, upd(Mcp.Health.update_regimen_item(id, "supplement", fields), id), frame}
  end

  defp upd({:ok, row}, _), do: Response.json(Response.tool(), row)
  defp upd({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")

  defp upd({:error, :no_fields}, _),
    do: Response.error(Response.tool(), "no_fields: provide at least one field to update")
end

defmodule Mcp.Tools.HealthDeleteSupplement do
  @moduledoc "Delete one supplement row by id; permanent — prefer stopping it via health.update_supplement with ended_on so history is kept. MUTATES only when confirm:true; otherwise a dry-run that echoes the target row. Kind-pinned: a medication id returns not_found."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "health.delete_supplement"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :id, :integer, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame),
    do:
      {:reply,
       del(Mcp.Health.delete_regimen_item(id, "supplement", Map.get(p, :confirm, false)), id),
       frame}

  defp del({:ok, r}, _), do: Response.json(Response.tool(), r)
  defp del({:error, :not_found}, id), do: Response.error(Response.tool(), "not_found id=#{id}")
end
