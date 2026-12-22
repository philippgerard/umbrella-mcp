defmodule Mcp.Health.Replay do
  @moduledoc """
  Privacy-bounded evidence capture for an offline Health replay.

  The replay reads the same compatibility surfaces as Inspector, Timeline,
  Insights, and Health-backed trigger conditions. Raw rows never leave this
  module: every consumer surface is reduced to a canonical digest and bounded
  counters before a report is returned.

  This module does not start repositories, providers, Oban, or the application.
  `Mix.Tasks.Mcp.Health.Replay` owns the disposable-copy runtime boundary.
  """

  alias Mcp.Health.{CanonicalHash, MetricCatalog, Providers}
  alias Mcp.Health.Whoop.SourceIdentity, as: WhoopSourceIdentity
  alias Mcp.Insights.{Discovery, Features}
  alias Mcp.Inspector.{Catalog, Page}
  alias Mcp.Repos.Health

  @schema_version 1
  @insights_days 365
  @timeline_limit 50
  @provider_tables [
    {"activity_events", "source = 'whoop'"},
    {"biometric_daily", "source IN ('whoop', 'withings')"},
    {"body_composition", "source = 'withings'"},
    {"vital_measurements", "source = 'withings'"}
  ]
  @foundation_tables ~w(
    health_source_instances
    health_ingest_batches
    health_ingest_batch_objects
    health_source_objects
    health_observations
    health_sessions
    health_session_segments
    health_provider_assessments
    health_daily_projections
    health_daily_projection_inputs
    health_legacy_projection_ownership
    health_provider_backfills
    health_sync_cursors
    provider_authorization_state
  )

  @type manifest :: map()

  @doc "Capture one deterministic, hash-only consumer manifest."
  @spec capture(DateTime.t(), keyword()) :: {:ok, manifest()} | {:error, String.t()}
  def capture(as_of, opts \\ [])

  def capture(%DateTime{} = as_of, opts) do
    timezone = Keyword.get(opts, :tz, Mcp.Health.tz())

    with {:ok, local_as_of} <- DateTime.shift_zone(as_of, timezone),
         {:ok, inspector} <- capture_component("inspector", &inspector_manifest/0),
         {:ok, timeline} <- capture_component("timeline", &timeline_manifest/0),
         {:ok, insights} <-
           capture_component("insights", fn -> insights_manifest(local_as_of) end),
         {:ok, trigger_conditions} <-
           capture_component("trigger_conditions", fn -> trigger_condition_manifest(as_of) end) do
      components = %{
        "inspector" => inspector,
        "timeline" => timeline,
        "insights" => insights,
        "trigger_conditions" => trigger_conditions
      }

      {:ok,
       %{
         "schema_version" => @schema_version,
         "components" => components,
         "digest" => CanonicalHash.sha256(components)
       }}
    else
      {:error, reason} -> {:error, to_string(reason)}
    end
  rescue
    error -> {:error, privacy_safe_error(error)}
  catch
    :exit, reason -> {:error, privacy_safe_exit(reason)}
  end

  def capture(_, _), do: {:error, "invalid_as_of"}

  @doc "Compare two manifests without disclosing their component digests."
  @spec compare(manifest(), manifest()) :: map()
  def compare(left, right) when is_map(left) and is_map(right) do
    left_components = left["components"] || %{}
    right_components = right["components"] || %{}

    checks =
      ~w(inspector timeline insights trigger_conditions)
      |> Map.new(fn component ->
        left_digest = component_digest(left_components[component])
        right_digest = component_digest(right_components[component])
        {component, is_binary(left_digest) and left_digest == right_digest}
      end)

    %{
      "compatible" =>
        left["schema_version"] == @schema_version and
          right["schema_version"] == @schema_version and
          Enum.all?(checks, &elem(&1, 1)),
      "checks" => checks
    }
  end

  def compare(_, _),
    do: %{"compatible" => false, "checks" => %{}, "error" => "invalid_manifest"}

  @doc "Run both provider legacy backfills using replay-only pseudonymous identities."
  @spec run_backfills(String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def run_backfills(seed, opts \\ [])

  def run_backfills(seed, opts) when is_binary(seed) and seed != "" do
    timezone = Keyword.get(opts, :tz, Mcp.Health.tz())
    lock_trans = fn _lock, fun -> fun.() end

    with {:ok, whoop_id} <- replay_connection_id("whoop", seed),
         {:ok, withings_id} <- replay_connection_id("withings", seed),
         whoop <-
           Mcp.Health.Whoop.Backfill.run(
             tz: timezone,
             connection_id: whoop_id,
             lock_trans: lock_trans
           ),
         withings <-
           Mcp.Health.Withings.Backfill.run(
             tz: timezone,
             connection_id: withings_id,
             lock_trans: lock_trans
           ) do
      summarize_backfills(whoop, withings)
    else
      {:error, code} when is_binary(code) -> {:error, %{"code" => code}}
    end
  end

  def run_backfills(_, _), do: {:error, %{"code" => "invalid_replay_seed"}}

  @doc "Hash provider compatibility rows without returning their values."
  @spec compatibility_digest() :: String.t()
  def compatibility_digest do
    @provider_tables
    |> Map.new(fn {table, predicate} -> {table, table_digest(table, predicate)} end)
    |> CanonicalHash.sha256()
  end

  @doc "Hash the normalized foundation for no-op replay verification."
  @spec foundation_digest() :: String.t()
  def foundation_digest do
    @foundation_tables
    |> Enum.filter(&table_exists?/1)
    |> Map.new(fn table -> {table, table_digest(table, "1 = 1")} end)
    |> CanonicalHash.sha256()
  end

  @doc "Return bounded structural checks for a migrated replay copy."
  @spec integrity_report() :: map()
  def integrity_report do
    %{
      "integrity_ok" => scalar("PRAGMA integrity_check") == "ok",
      "foreign_key_violations" => row_count("PRAGMA foreign_key_check"),
      "accepted_batches" => batch_count("accepted"),
      "failed_batches" => batch_count("failed"),
      "unmaterialized_current_objects" =>
        scalar("""
        SELECT COUNT(*) FROM health_source_objects
        WHERE is_current = 1
          AND projection_state NOT IN ('projected', 'tombstoned')
        """) || 0
    }
  rescue
    _ ->
      %{
        "integrity_ok" => false,
        "foreign_key_violations" => -1,
        "accepted_batches" => -1,
        "failed_batches" => -1,
        "unmaterialized_current_objects" => -1
      }
  end

  @doc "Validate every normalized typed fact against the code-owned catalog."
  @spec semantic_report() :: map()
  def semantic_report do
    observations = observation_rows()
    assessments = assessment_rows()
    sessions = session_rows()
    projections = projection_rows()

    invalid_observations = Enum.count(observations, &(not valid_observation?(&1)))
    invalid_assessments = Enum.count(assessments, &(not valid_assessment?(&1)))
    invalid_sessions = Enum.count(sessions, &(not valid_session?(&1)))
    invalid_projections = Enum.count(projections, &(not valid_projection?(&1)))

    hrv_method_violations =
      scalar("""
      SELECT COUNT(*) FROM health_observations
      WHERE (metric_id = 'hrv.rmssd' AND method != 'rmssd')
         OR (metric_id = 'hrv.sdnn' AND method != 'sdnn')
      """) || 0

    invalid_total =
      invalid_observations + invalid_assessments + invalid_sessions + invalid_projections +
        hrv_method_violations

    %{
      "valid" => invalid_total == 0,
      "invalid_observations" => invalid_observations,
      "invalid_assessments" => invalid_assessments,
      "invalid_sessions" => invalid_sessions,
      "invalid_daily_projections" => invalid_projections,
      "hrv_method_violations" => hrv_method_violations,
      "observation_count" => length(observations),
      "assessment_count" => length(assessments),
      "session_count" => length(sessions),
      "daily_projection_count" => length(projections),
      "current_source_object_count" =>
        scalar("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1") || 0,
      "legacy_ownership_count" =>
        scalar("SELECT COUNT(*) FROM health_legacy_projection_ownership") || 0,
      "source_objects_with_unmapped_fields" =>
        scalar("SELECT COUNT(*) FROM health_source_objects WHERE unmapped_count > 0") || 0,
      "unmapped_field_count" =>
        scalar("SELECT COALESCE(SUM(unmapped_count), 0) FROM health_source_objects") || 0
    }
  rescue
    _ ->
      %{
        "valid" => false,
        "invalid_observations" => -1,
        "invalid_assessments" => -1,
        "invalid_sessions" => -1,
        "invalid_daily_projections" => -1,
        "hrv_method_violations" => -1,
        "observation_count" => -1,
        "assessment_count" => -1,
        "session_count" => -1,
        "daily_projection_count" => -1,
        "current_source_object_count" => -1,
        "legacy_ownership_count" => -1,
        "source_objects_with_unmapped_fields" => -1,
        "unmapped_field_count" => -1
      }
  end

  @doc "Strip internal digests and retain only privacy-safe counts and outcomes."
  @spec public_manifest(manifest()) :: map()
  def public_manifest(%{"components" => components}) do
    inspector = components["inspector"] || %{}
    timeline = components["timeline"] || %{}
    insights = components["insights"] || %{}
    trigger_conditions = components["trigger_conditions"] || %{}

    %{
      "schema_version" => @schema_version,
      "inspector" => %{
        "collection_count" => inspector["collection_count"] || 0,
        "row_count" => inspector["row_count"] || 0
      },
      "timeline" => %{"day_count" => timeline["day_count"] || 0},
      "insights" => %{
        "window_days" => insights["window_days"] || 0,
        "candidate_count" => insights["candidate_count"] || 0,
        "sources_skipped" => insights["sources_skipped"] || [],
        "truncated" => insights["truncated"] || []
      },
      "trigger_conditions" => %{
        "trigger_count" => trigger_conditions["trigger_count"] || 0,
        "decision_counts" => trigger_conditions["decision_counts"] || %{}
      }
    }
  end

  def public_manifest(_),
    do: %{"schema_version" => @schema_version, "error" => "invalid_manifest"}

  defp inspector_manifest do
    collections = Catalog.collections(:health)

    with {:ok, manifests} <- map_while_ok(collections, &inspector_collection/1) do
      by_name = Map.new(manifests, &{&1["collection"], &1})

      {:ok,
       %{
         "collection_count" => length(manifests),
         "row_count" => Enum.sum(Enum.map(manifests, & &1["row_count"])),
         "collections" => by_name,
         "digest" => CanonicalHash.sha256(by_name)
       }}
    end
  end

  defp inspector_collection(collection) do
    case inspector_pages(collection.name, nil, [], 0) do
      {:ok, rows, count} ->
        {:ok,
         %{
           "collection" => Atom.to_string(collection.name),
           "row_count" => count,
           "digest" => CanonicalHash.sha256(rows)
         }}

      {:error, reason} ->
        {:error, "inspector_#{collection.name}_#{safe_reason(reason)}"}
    end
  rescue
    _ -> {:error, "inspector_#{collection.name}_capture_failed"}
  catch
    :exit, _ -> {:error, "inspector_#{collection.name}_capture_failed"}
  end

  defp inspector_pages(collection, cursor, acc, count) do
    opts = if cursor, do: %{cursor: cursor}, else: %{}

    case Mcp.Inspector.list_rows(:health, collection, opts) do
      {:ok, %Page{rows: rows, next_cursor: next_cursor}} ->
        shaped = Enum.map(rows, &canonical_inspector_row/1)

        next_acc = acc ++ shaped
        next_count = count + length(rows)

        if next_cursor,
          do: inspector_pages(collection, next_cursor, next_acc, next_count),
          else: {:ok, next_acc, next_count}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp timeline_manifest do
    dates = health_dates()

    with {:ok, days} <-
           map_while_ok(dates, fn date ->
             case Mcp.Timeline.health_day(date, @timeline_limit) do
               {:ok, rows} ->
                 {:ok, %{"date" => Date.to_iso8601(date), "rows" => rows}}

               {:error, _reason} ->
                 {:error, "timeline_health_unavailable"}
             end
           end) do
      {:ok,
       %{
         "day_count" => length(days),
         "digest" => CanonicalHash.sha256(days)
       }}
    end
  end

  defp insights_manifest(local_as_of) do
    to = local_as_of |> DateTime.to_date() |> Date.add(-1)
    from = Date.add(to, -(@insights_days - 1))

    case Features.build(from, to) do
      {:ok, matrix} ->
        candidates = Discovery.scan(matrix)
        skipped = source_names(matrix["sources_skipped"] || [])
        truncated = Enum.sort(matrix["truncated"] || [])

        {:ok,
         %{
           "window_days" => @insights_days,
           "candidate_count" => length(candidates),
           "sources_skipped" => skipped,
           "truncated" => truncated,
           "matrix_digest" => CanonicalHash.sha256(matrix),
           "candidate_digest" => CanonicalHash.sha256(candidates),
           "digest" => CanonicalHash.sha256([matrix, candidates])
         }}

      {:error, _reason} ->
        {:error, "insights_unavailable"}
    end
  end

  defp trigger_condition_manifest(as_of) do
    triggers =
      Mcp.Triggers.list()
      |> Enum.filter(fn trigger ->
        trigger["enabled"] and trigger["kind"] == "condition" and
          String.starts_with?(trigger["metric"] || "", "health.")
      end)

    plans =
      Enum.map(triggers, fn trigger ->
        result = replay_metric_result(trigger, as_of)

        if Code.ensure_loaded?(Mcp.Triggers.Replay) do
          trigger
          |> Mcp.Triggers.Replay.plan_condition(result, now: as_of)
          |> normalize_plan()
        else
          %{"decision" => "planner_unavailable"}
        end
      end)

    decisions =
      plans
      |> Enum.map(&plan_decision/1)
      |> Enum.frequencies()

    {:ok,
     %{
       "trigger_count" => length(triggers),
       "decision_counts" => decisions,
       "digest" => CanonicalHash.sha256(plans)
     }}
  rescue
    _ -> {:error, "trigger_conditions_unavailable"}
  end

  defp replay_metric_result(%{"metric" => "health.weight_latest", "metric_args" => args}, _as_of),
    do: Mcp.Triggers.Metrics.fetch("health.weight_latest", args || %{})

  defp replay_metric_result(
         %{"metric" => "health.sync_stale_hours", "metric_args" => %{"source" => source}},
         as_of
       ) do
    last_success =
      Providers.sync_states(source)
      |> Enum.map(& &1.last_success_at)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(fn -> nil end)

    case last_success do
      nil ->
        {:no_value, "never_synced"}

      milliseconds ->
        value = (DateTime.to_unix(as_of, :millisecond) - milliseconds) / 3_600_000
        {:ok, Float.round(value, 1), %{"unit" => "hours"}}
    end
  end

  defp replay_metric_result(_trigger, _as_of), do: {:error, "unsupported_replay_metric"}

  defp plan_decision({:ok, plan}) when is_map(plan), do: to_string(plan["decision"] || "unknown")
  defp plan_decision(%{} = plan), do: to_string(plan["decision"] || "unknown")
  defp plan_decision({:error, reason}), do: "error:#{safe_reason(reason)}"
  defp plan_decision(_), do: "unknown"

  defp normalize_plan({:ok, plan}) when is_map(plan), do: plan

  defp normalize_plan({:error, code}),
    do: %{"decision" => "error", "code" => safe_reason(code)}

  defp normalize_plan(_), do: %{"decision" => "error", "code" => "invalid_plan"}

  defp health_dates do
    %{rows: rows} =
      Health.query!(
        """
        SELECT DISTINCT local_date FROM (
          SELECT local_date FROM activity_events
          UNION ALL SELECT local_date FROM biometric_daily
          UNION ALL SELECT local_date FROM body_composition
          UNION ALL SELECT local_date FROM vital_measurements
          UNION ALL SELECT local_date FROM symptom_observations
        )
        WHERE local_date IS NOT NULL
        ORDER BY local_date
        """,
        []
      )

    Enum.flat_map(rows, fn
      [date] when is_binary(date) ->
        case Date.from_iso8601(date) do
          {:ok, parsed} -> [parsed]
          _ -> []
        end

      _ ->
        []
    end)
  end

  defp observation_rows do
    query_maps("""
    SELECT observation_key, metric_id, value, unit, method, started_at, ended_at,
           local_date, time_semantics, completeness
    FROM health_observations
    """)
  end

  defp assessment_rows do
    query_maps("""
    SELECT assessment.assessment_key, assessment.assessment_id, assessment.state,
           assessment.value, assessment.unit, assessment.period_start,
           assessment.period_end, assessment.local_date, assessment.time_semantics,
           assessment.completeness, object.producer
    FROM health_provider_assessments assessment
    JOIN health_source_objects object ON object.id = assessment.source_object_id
    """)
  end

  defp session_rows do
    segments =
      query_maps("""
      SELECT session_id, segment_key, segment_kind, canonical_label, provider_label,
             started_at, ended_at
      FROM health_session_segments
      ORDER BY session_id, id
      """)
      |> Enum.group_by(& &1["session_id"])

    query_maps("""
    SELECT session.id, session.session_key, session.session_kind,
           session.canonical_type, session.provider_type, session.started_at,
           session.ended_at, session.local_date, session.time_semantics,
           session.completeness, object.timezone
    FROM health_sessions session
    JOIN health_source_objects object ON object.id = session.source_object_id
    """)
    |> Enum.map(fn session ->
      session_segments =
        segments
        |> Map.get(session["id"], [])
        |> Enum.map(fn segment ->
          %{
            "key" => segment["segment_key"],
            "segment_kind" => segment["segment_kind"],
            "canonical_label" => segment["canonical_label"],
            "provider_label" => segment["provider_label"],
            "started_at" => segment["started_at"],
            "ended_at" => segment["ended_at"]
          }
        end)

      session
      |> Map.put("key", session["session_key"])
      |> Map.put("segments", session_segments)
    end)
  end

  defp projection_rows do
    query_maps("""
    SELECT metric_id, method, local_date, time_semantics, value, unit,
           completeness, resolution_state, lineage_conflict_group_count
    FROM health_daily_projections
    """)
  end

  defp valid_observation?(row) do
    observation =
      row
      |> Map.put("key", row["observation_key"])
      |> Map.delete("observation_key")

    match?({:ok, _}, MetricCatalog.validate_observation(observation))
  end

  defp valid_assessment?(row) do
    {producer, assessment} = Map.pop(row, "producer")

    assessment =
      assessment
      |> Map.put("key", assessment["assessment_key"])
      |> Map.delete("assessment_key")

    match?({:ok, _}, MetricCatalog.validate_assessment(assessment, producer))
  end

  defp valid_session?(row) do
    {timezone, row} = Map.pop(row, "timezone")

    session =
      row
      |> Map.put("key", row["session_key"])
      |> Map.drop(["id", "session_key"])

    match?({:ok, _}, MetricCatalog.validate_session(session, timezone))
  end

  defp valid_projection?(projection) do
    with {:ok, spec} <- MetricCatalog.fetch_metric(projection["metric_id"]),
         true <- projection["method"] in Map.keys(spec.methods),
         true <- projection["unit"] == spec.unit,
         true <- projection["time_semantics"] in spec.time_semantics,
         true <- projection["completeness"] in MetricCatalog.completeness_states(),
         {:ok, _date} <- Date.from_iso8601(projection["local_date"]),
         true <- valid_projection_value?(projection, spec) do
      true
    else
      _ -> false
    end
  end

  defp valid_projection_value?(
         %{
           "resolution_state" => "lineage_conflict",
           "value" => nil,
           "lineage_conflict_group_count" => count
         },
         _spec
       )
       when is_integer(count) and count > 0,
       do: true

  defp valid_projection_value?(
         %{
           "resolution_state" => "resolved",
           "value" => value,
           "lineage_conflict_group_count" => 0
         },
         spec
       )
       when is_number(value) do
    (is_nil(spec.min) or value >= spec.min) and (is_nil(spec.max) or value <= spec.max)
  end

  defp valid_projection_value?(_projection, _spec), do: false

  defp replay_connection_id(provider, seed) do
    with {:ok, legacy_connection_ids} <- legacy_connection_ids(provider) do
      candidates =
        [
          scalar(
            "SELECT connection_id FROM health_provider_backfills WHERE provider = ? ORDER BY version DESC LIMIT 1",
            [provider]
          ),
          scalar(
            "SELECT connection_id FROM provider_authorization_state WHERE provider = ? LIMIT 1",
            [provider]
          )
        ] ++ source_connection_ids(provider) ++ legacy_connection_ids

      case candidates |> Enum.filter(&valid_connection_id?/1) |> Enum.uniq() do
        [] -> {:ok, "account:" <> CanonicalHash.sha256(["offline-replay", provider, seed])}
        [connection_id] -> {:ok, connection_id}
        _ -> {:error, "ambiguous_replay_identity"}
      end
    end
  end

  defp legacy_connection_ids("whoop") do
    %{rows: rows} =
      Health.query!(
        """
        SELECT raw_payload
        FROM activity_events
        WHERE source = 'whoop' AND source_event_id LIKE 'whoop-workout-%'
        UNION ALL
        SELECT raw_payload
        FROM biometric_daily
        WHERE source = 'whoop' AND source_event_id LIKE 'whoop-cycle-%'
        """,
        []
      )

    rows
    |> Enum.flat_map(fn [raw_payload] -> legacy_whoop_user_ids(raw_payload) end)
    |> Enum.reduce_while({:ok, []}, fn user_id, {:ok, connection_ids} ->
      case WhoopSourceIdentity.from_profile(%{"user_id" => user_id}) do
        {:ok, connection_id} -> {:cont, {:ok, [connection_id | connection_ids]}}
        {:error, _reason} -> {:halt, {:error, "invalid_replay_identity"}}
      end
    end)
  end

  defp legacy_connection_ids(_provider), do: {:ok, []}

  defp legacy_whoop_user_ids(raw_payload) when is_binary(raw_payload) do
    case Jason.decode(raw_payload) do
      {:ok, payload} when is_map(payload) -> legacy_whoop_user_ids(payload)
      _ -> []
    end
  end

  defp legacy_whoop_user_ids(payload) when is_map(payload) do
    [
      payload["user_id"],
      nested_user_id(payload, "cycle"),
      nested_user_id(payload, "recovery"),
      nested_user_id(payload, "sleep")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp legacy_whoop_user_ids(_raw_payload), do: []

  defp nested_user_id(payload, key) do
    case payload[key] do
      nested when is_map(nested) -> nested["user_id"]
      _ -> nil
    end
  end

  defp source_connection_ids(provider) do
    if table_exists?("health_source_instances") do
      %{rows: rows} =
        Health.query!(
          "SELECT DISTINCT connection_id FROM health_source_instances WHERE connector = ?",
          [provider]
        )

      Enum.map(rows, &List.first/1)
    else
      []
    end
  end

  defp valid_connection_id?("account:" <> digest),
    do: byte_size(digest) == 64 and String.match?(digest, ~r/\A[0-9a-f]{64}\z/)

  defp valid_connection_id?(_), do: false

  defp summarize_backfills({:ok, whoop}, {:ok, withings}) do
    {:ok,
     %{
       "whoop" => summarize_backfill(whoop),
       "withings" => summarize_backfill(withings)
     }}
  end

  defp summarize_backfills(whoop, withings) do
    {:error,
     %{
       "code" => "backfill_failed",
       "whoop" => summarize_backfill(whoop),
       "withings" => summarize_backfill(withings)
     }}
  end

  defp summarize_backfill({:ok, value}), do: summarize_backfill(value)

  defp summarize_backfill({:error, value}) when is_map(value) do
    %{
      "status" => "error",
      "operation" => nil,
      "processed_count" => value[:processed_count] || value["processed_count"] || 0,
      "error_count" => value[:error_count] || value["error_count"] || 1,
      "code" => safe_reason(value[:code] || value["code"])
    }
  end

  defp summarize_backfill(value) when is_map(value) do
    %{
      "status" => safe_reason(value[:status] || value["status"] || "ok"),
      "operation" => safe_reason(value[:operation] || value["operation"]),
      "processed_count" => value[:processed_count] || value["processed_count"] || 0,
      "error_count" => 0
    }
  end

  defp summarize_backfill(_),
    do: %{"status" => "error", "processed_count" => 0, "error_count" => 1}

  defp table_digest(table, predicate) do
    if table_exists?(table) do
      %{columns: columns, rows: rows} =
        Health.query!(
          "SELECT * FROM #{quote_identifier(table)} WHERE #{predicate} ORDER BY rowid",
          []
        )

      CanonicalHash.sha256(%{"columns" => columns, "rows" => rows})
    else
      CanonicalHash.sha256(%{"missing" => true})
    end
  end

  defp table_exists?(table) do
    scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?", [table]) == 1
  end

  defp batch_count(status) do
    if table_exists?("health_ingest_batches") do
      scalar("SELECT COUNT(*) FROM health_ingest_batches WHERE status = ?", [status]) || 0
    else
      -1
    end
  end

  defp row_count(sql) do
    %{rows: rows} = Health.query!(sql, [])
    length(rows)
  end

  defp scalar(sql, params \\ []) do
    case Health.query!(sql, params).rows do
      [[value] | _] -> value
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp query_maps(sql, params \\ []) do
    %{columns: columns, rows: rows} = Health.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end

  defp map_while_ok(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp capture_component(name, fun) when is_binary(name) and is_function(fun, 0) do
    fun.()
  rescue
    _ -> {:error, name <> "_capture_failed"}
  catch
    :exit, _ -> {:error, name <> "_capture_failed"}
  end

  @doc false
  def canonical_inspector_row(%Mcp.Inspector.Row{} = row) do
    %{
      "id" => row.id,
      "values" => row.values,
      "interpretations" =>
        Map.new(row.interpretations, fn {field, interpretation} ->
          {to_string(field),
           Map.new(interpretation, fn {key, value} ->
             {to_string(key), normalize_interpretation_value(value)}
           end)}
        end)
    }
  end

  defp normalize_interpretation_value(value) when is_atom(value), do: Atom.to_string(value)

  defp normalize_interpretation_value(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: value

  defp source_names(rows) do
    rows
    |> Enum.map(fn row -> row["source"] || row[:source] || "unknown" end)
    |> Enum.map(&safe_reason/1)
    |> Enum.sort()
  end

  defp component_digest(%{"digest" => digest}) when is_binary(digest), do: digest
  defp component_digest(_), do: nil

  defp quote_identifier(identifier), do: "\"" <> identifier <> "\""

  defp safe_reason(nil), do: nil
  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp safe_reason(reason) when is_binary(reason) do
    reason
    |> String.replace(~r/[^a-zA-Z0-9_.:-]/u, "_")
    |> String.slice(0, 80)
  end

  defp safe_reason(_), do: "unknown"

  defp privacy_safe_error(%{__struct__: module}) do
    module |> Module.split() |> Enum.join(".") |> then(&"replay_error:#{&1}")
  end

  defp privacy_safe_exit(_), do: "replay_exit"
end
