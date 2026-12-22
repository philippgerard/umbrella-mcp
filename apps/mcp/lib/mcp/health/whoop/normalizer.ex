defmodule Mcp.Health.Whoop.Normalizer do
  @moduledoc false

  alias Mcp.Health.{CanonicalHash, Ingest}
  alias Mcp.Health.Whoop.{Mapping, SourceIdentity, WakeDate}
  alias Mcp.Repos.Health, as: Repo

  @mapping_version 1
  @kj_per_kcal 4.184

  def mapping_version, do: @mapping_version

  def ingest_workout(workout, timezone, opts \\ []) do
    with {:ok, object} <- workout_object(workout, timezone) do
      ingest_objects([object], opts)
    end
  end

  def ingest_cycle_group(cycle, recovery, sleep, timezone, opts \\ []) do
    with {:ok, {mapping_recovery, mapping_sleep}} <-
           mapping_dependencies(cycle, recovery, sleep, opts),
         {:ok, objects} <-
           cycle_group_objects(
             cycle,
             recovery,
             sleep,
             timezone,
             mapping_recovery,
             mapping_sleep
           ) do
      ingest_objects(objects, opts)
    end
  end

  def ingest_recovery(recovery, cycle, sleep, timezone, opts \\ []) do
    with {:ok, object} <- recovery_object(recovery, cycle, sleep, timezone) do
      ingest_objects([object], opts)
    end
  end

  def ingest_sleep(sleep, timezone, opts \\ []) do
    with {:ok, object} <- sleep_object(sleep, timezone) do
      ingest_objects([object], opts)
    end
  end

  def ingest_legacy_activity(row, timezone) do
    ingest_legacy_activity(row, timezone, [])
  end

  def ingest_legacy_activity(row, timezone, opts) do
    with {:ok, raw} <- decode_raw(row["raw_payload"]),
         external_id when is_binary(external_id) <-
           strip_prefix(row["source_event_id"], "whoop-workout-"),
         raw <-
           raw
           |> Map.put_new("id", external_id)
           |> Map.put_new("start", row["started_at"])
           |> Map.put_new("end", row["ended_at"]),
         {:ok, object} <- workout_object(raw, timezone) do
      object = force_local_date(object, row["local_date"])

      ingest_objects([object],
        transport_kind: "legacy",
        projection_mode: "historical_backfill",
        connection_id: opts[:connection_id]
      )
    else
      _ -> {:error, "invalid_legacy_workout"}
    end
  end

  def ingest_legacy_biometric(row, timezone) do
    ingest_legacy_biometric(row, timezone, [])
  end

  def ingest_legacy_biometric(row, timezone, opts) do
    with {:ok, %{"cycle" => cycle} = raw} <- decode_raw(row["raw_payload"]),
         true <- is_map(cycle),
         external_id when is_binary(external_id) <-
           strip_prefix(row["source_event_id"], "whoop-cycle-"),
         cycle <- Map.put_new(cycle, "id", external_id),
         {:ok, objects} <-
           cycle_group_objects(cycle, raw["recovery"], raw["sleep"], timezone) do
      objects = Enum.map(objects, &force_local_date(&1, row["local_date"]))

      ingest_objects(objects,
        transport_kind: "legacy",
        projection_mode: "historical_backfill",
        connection_id: opts[:connection_id]
      )
    else
      _ -> {:error, "invalid_legacy_cycle"}
    end
  end

  def workout_object(workout, timezone) when is_map(workout) and is_binary(timezone) do
    with {:ok, external_id} <- external_id(workout["id"]),
         {:ok, started_at, ended_at} <- strict_interval(workout["start"], workout["end"]),
         {:ok, local_date} <- local_date(started_at, timezone) do
      state = score_state(workout)
      score = available_score(workout)
      strain = numeric(score["strain"])
      completeness = workout_completeness(workout)

      canonical_type =
        workout["sport_name"]
        |> Mapping.map_sport_name()
        |> Mapping.refine_kind_by_strain(strain)

      observations =
        []
        |> add_observation(
          "active_energy",
          "activity.active_energy",
          kcal(score["kilojoule"]),
          "kcal",
          "workout_sum",
          local_date,
          "session",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "distance",
          "activity.distance",
          numeric(score["distance_meter"]),
          "m",
          "workout_sum",
          local_date,
          "session",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "average_heart_rate",
          "heart_rate.average",
          numeric(score["average_heart_rate"]),
          "bpm",
          "provider_summary",
          local_date,
          "session",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "maximum_heart_rate",
          "heart_rate.maximum",
          numeric(score["max_heart_rate"]),
          "bpm",
          "provider_summary",
          local_date,
          "session",
          completeness,
          started_at,
          ended_at
        )

      assessments = [
        assessment(
          "workout_strain",
          "whoop.workout_strain",
          state,
          strain,
          local_date,
          "session",
          completeness,
          started_at,
          ended_at
        )
      ]

      {:ok,
       base_object(
         "whoop.workout",
         external_id,
         workout,
         started_at,
         ended_at,
         local_date,
         "session",
         timezone,
         observations,
         [
           %{
             "key" => "workout",
             "session_kind" => "workout",
             "canonical_type" => canonical_type,
             "provider_type" => workout["sport_name"],
             "started_at" => started_at,
             "ended_at" => ended_at,
             "local_date" => local_date,
             "time_semantics" => "session",
             "completeness" => completeness,
             "segments" => []
           }
         ],
         assessments,
         if(Mapping.mapped?(workout["sport_name"]), do: 0, else: 1)
       )}
    end
  end

  def workout_object(_, _), do: {:error, "invalid_workout"}

  def cycle_group_objects(cycle, recovery, sleep, timezone)
      when is_map(cycle) and is_binary(timezone) do
    cycle_group_objects(cycle, recovery, sleep, timezone, recovery, sleep)
  end

  def cycle_group_objects(_, _, _, _), do: {:error, "invalid_cycle_group"}

  defp cycle_group_objects(
         cycle,
         recovery,
         sleep,
         timezone,
         mapping_recovery,
         mapping_sleep
       )
       when is_map(cycle) and is_binary(timezone) do
    with :ok <- validate_cycle_recovery(cycle, mapping_recovery),
         joined_sleep <- eligible_joined_sleep(mapping_recovery, mapping_sleep),
         {:ok, cycle_object} <- cycle_object(cycle, joined_sleep, timezone),
         {:ok, optional_recovery} <- optional_recovery(recovery, cycle, joined_sleep, timezone),
         {:ok, optional_sleep} <- optional_sleep(sleep, timezone) do
      {:ok, [cycle_object] ++ optional_recovery ++ optional_sleep}
    end
  end

  def cycle_object(cycle, sleep, timezone) do
    with {:ok, external_id} <- external_id(cycle["id"]),
         {:ok, local_date} <- wake_date(cycle, sleep, timezone) do
      state = score_state(cycle)
      score = available_score(cycle)
      completeness = cycle_completeness(cycle)
      {started_at, ended_at} = optional_interval(cycle["start"], cycle["end"])

      observations =
        []
        |> add_observation(
          "total_energy",
          "energy.total",
          kcal(score["kilojoule"]),
          "kcal",
          "provider_summary",
          local_date,
          "physiological_cycle",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "average_heart_rate",
          "heart_rate.average",
          numeric(score["average_heart_rate"]),
          "bpm",
          "provider_summary",
          local_date,
          "physiological_cycle",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "maximum_heart_rate",
          "heart_rate.maximum",
          numeric(score["max_heart_rate"]),
          "bpm",
          "provider_summary",
          local_date,
          "physiological_cycle",
          completeness,
          started_at,
          ended_at
        )

      assessments = [
        assessment(
          "cycle_strain",
          "whoop.strain",
          state,
          numeric(score["strain"]),
          local_date,
          "physiological_cycle",
          completeness,
          started_at,
          ended_at
        )
      ]

      object =
        base_object(
          "whoop.cycle",
          external_id,
          cycle,
          started_at,
          ended_at,
          local_date,
          "physiological_cycle",
          timezone,
          observations,
          [],
          assessments,
          0
        )

      {:ok, Map.put(object, "revision_inputs", cycle_revision_inputs(sleep))}
    end
  end

  def recovery_object(recovery, cycle, sleep, timezone)
      when is_map(recovery) and is_binary(timezone) do
    with :ok <- validate_cycle_recovery(cycle, recovery),
         {:ok, external_id} <- external_id(recovery["cycle_id"]),
         {:ok, local_date} <- recovery_date(cycle, sleep, recovery, timezone) do
      state = recovery_state(recovery)
      score = available_score(recovery)
      completeness = if(state in ~w(available calibrating), do: "complete", else: "unknown")
      {started_at, ended_at} = sleep_interval(sleep)

      observations =
        []
        |> add_observation(
          "hrv_rmssd",
          "hrv.rmssd",
          numeric(score["hrv_rmssd_milli"]),
          "ms",
          "rmssd",
          local_date,
          "sleep_day",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "resting_heart_rate",
          "heart_rate.resting",
          numeric(score["resting_heart_rate"]),
          "bpm",
          "resting_estimate",
          local_date,
          "sleep_day",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "oxygen_saturation",
          "oxygen_saturation",
          numeric(score["spo2_percentage"]),
          "percent",
          "provider_summary",
          local_date,
          "sleep_day",
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "skin_temperature",
          "skin.temperature",
          numeric(score["skin_temp_celsius"]),
          "degC",
          "provider_summary",
          local_date,
          "sleep_day",
          completeness,
          started_at,
          ended_at
        )

      {:ok,
       base_object(
         "whoop.recovery",
         external_id,
         recovery,
         started_at,
         ended_at,
         local_date,
         "physiological_cycle",
         timezone,
         observations,
         [],
         [
           assessment(
             "recovery",
             "whoop.recovery_score",
             state,
             numeric(score["recovery_score"]),
             local_date,
             "physiological_cycle",
             completeness,
             started_at,
             ended_at
           )
         ],
         0
       )}
    end
  end

  def recovery_object(_, _, _, _), do: {:error, "invalid_recovery"}

  def sleep_object(sleep, timezone) when is_map(sleep) and is_binary(timezone) do
    with {:ok, external_id} <- external_id(sleep["id"]),
         {:ok, started_at, ended_at} <- strict_interval(sleep["start"], sleep["end"]),
         {:ok, local_date} <- local_date(ended_at, timezone) do
      state = score_state(sleep)
      score = available_score(sleep)
      completeness = if(state == "available", do: "complete", else: "unknown")
      semantics = if(sleep["nap"] == true, do: "session", else: "sleep_day")
      stage = score["stage_summary"] || %{}

      observations =
        []
        |> add_observation(
          "sleep_duration",
          "sleep.duration",
          sleep_minutes(stage),
          "min",
          "session_derived",
          local_date,
          semantics,
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "in_bed_duration",
          "sleep.in_bed_duration",
          millis_to_minutes(stage["total_in_bed_time_milli"]),
          "min",
          "provider_summary",
          local_date,
          semantics,
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "sleep_efficiency",
          "sleep.efficiency",
          percentage_ratio(score["sleep_efficiency_percentage"]),
          "ratio",
          "provider_summary",
          local_date,
          semantics,
          completeness,
          started_at,
          ended_at
        )
        |> add_observation(
          "respiratory_rate",
          "respiratory_rate",
          numeric(score["respiratory_rate"]),
          "breaths/min",
          "provider_summary",
          local_date,
          semantics,
          completeness,
          started_at,
          ended_at
        )

      assessments = [
        assessment(
          "sleep_performance",
          "whoop.sleep_performance",
          state,
          numeric(score["sleep_performance_percentage"]),
          local_date,
          semantics,
          completeness,
          started_at,
          ended_at
        ),
        assessment(
          "sleep_consistency",
          "whoop.sleep_consistency",
          state,
          numeric(score["sleep_consistency_percentage"]),
          local_date,
          semantics,
          completeness,
          started_at,
          ended_at
        )
      ]

      {:ok,
       base_object(
         "whoop.sleep",
         external_id,
         sleep,
         started_at,
         ended_at,
         local_date,
         semantics,
         timezone,
         observations,
         [
           %{
             "key" => "sleep",
             "session_kind" => "sleep",
             "canonical_type" => "sleep",
             "provider_type" => if(sleep["nap"] == true, do: "nap", else: "main_sleep"),
             "started_at" => started_at,
             "ended_at" => ended_at,
             "local_date" => local_date,
             "time_semantics" => semantics,
             "completeness" => completeness,
             "segments" => []
           }
         ],
         assessments,
         0
       )}
    end
  end

  def sleep_object(_, _), do: {:error, "invalid_sleep"}

  defp ingest_objects(objects, opts) do
    transport_kind = Keyword.get(opts, :transport_kind, "cloud_pull")
    projection_mode = Keyword.get(opts, :projection_mode, "live")
    connection_id = Keyword.get(opts, :connection_id)

    if is_binary(connection_id) and connection_id != "" do
      command = %{
        "source" => %{
          "connector" => "whoop",
          "connection_id" => connection_id,
          "transport_kind" => transport_kind
        },
        "idempotency_key" => idempotency_key(objects),
        "schema_version" => 1,
        "objects" => objects
      }

      with :ok <- validate_source_identity(objects, connection_id) do
        Ingest.ingest_provider_batch(command, projection_mode: projection_mode)
      end
    else
      {:error, "missing_source_identity"}
    end
  end

  defp validate_source_identity(objects, connection_id) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      case get_in(object, ["payload", "user_id"]) do
        nil ->
          {:cont, :ok}

        user_id ->
          case SourceIdentity.from_profile(%{"user_id" => user_id}) do
            {:ok, ^connection_id} -> {:cont, :ok}
            _ -> {:halt, {:error, "source_identity_mismatch"}}
          end
      end
    end)
  end

  defp base_object(
         resource_kind,
         external_id,
         payload,
         started_at,
         ended_at,
         local_date,
         time_semantics,
         timezone,
         observations,
         sessions,
         assessments,
         unmapped_count
       ) do
    %{
      "resource_kind" => resource_kind,
      "external_id" => external_id,
      "provider_revision" => provider_revision(payload),
      "mapping_version" => @mapping_version,
      "producer" => "whoop",
      "device_id" => "",
      "lineage_key" => CanonicalHash.sha256(["whoop", resource_kind, external_id]),
      "started_at" => started_at,
      "ended_at" => ended_at,
      "local_date" => local_date,
      "time_semantics" => time_semantics,
      "timezone" => timezone,
      "payload" => payload,
      "observations" => observations,
      "sessions" => sessions,
      "assessments" => assessments,
      "unmapped_count" => unmapped_count
    }
  end

  defp assessment(key, id, state, value, local_date, semantics, completeness, start, stop) do
    state =
      if state in ~w(available calibrating) and not is_number(value),
        do: "unknown",
        else: state

    %{
      "key" => key,
      "assessment_id" => id,
      "state" => state,
      "value" => if(state in ~w(available calibrating), do: value, else: nil),
      "unit" => "score",
      "period_start" => start,
      "period_end" => stop,
      "local_date" => local_date,
      "time_semantics" => semantics,
      "completeness" => completeness
    }
    |> drop_invalid_interval()
  end

  defp add_observation(
         observations,
         _key,
         _metric,
         nil,
         _unit,
         _method,
         _date,
         _semantics,
         _completeness,
         _start,
         _stop
       ),
       do: observations

  defp add_observation(
         observations,
         key,
         metric,
         value,
         unit,
         method,
         date,
         semantics,
         completeness,
         start,
         stop
       ) do
    observation =
      %{
        "key" => key,
        "metric_id" => metric,
        "value" => value,
        "unit" => unit,
        "method" => method,
        "started_at" => start,
        "ended_at" => stop,
        "local_date" => date,
        "time_semantics" => semantics,
        "completeness" => completeness
      }
      |> drop_invalid_interval()

    observations ++ [observation]
  end

  defp drop_invalid_interval(%{"started_at" => start, "ended_at" => stop} = item) do
    if valid_interval?(start, stop),
      do: item,
      else: item |> Map.put("started_at", nil) |> Map.put("ended_at", nil)
  end

  defp drop_invalid_interval(%{"period_start" => start, "period_end" => stop} = item) do
    if valid_interval?(start, stop),
      do: item,
      else: item |> Map.put("period_start", nil) |> Map.put("period_end", nil)
  end

  defp force_local_date(object, local_date) do
    object
    |> Map.put("local_date", local_date)
    |> Map.update!(
      "observations",
      &Enum.map(&1, fn item -> Map.put(item, "local_date", local_date) end)
    )
    |> Map.update!(
      "sessions",
      &Enum.map(&1, fn item -> Map.put(item, "local_date", local_date) end)
    )
    |> Map.update!(
      "assessments",
      &Enum.map(&1, fn item -> Map.put(item, "local_date", local_date) end)
    )
  end

  defp optional_recovery(nil, _cycle, _sleep, _timezone), do: {:ok, []}

  defp optional_recovery(recovery, cycle, sleep, timezone) do
    case recovery_object(recovery, cycle, sleep, timezone) do
      {:ok, object} -> {:ok, [object]}
      error -> error
    end
  end

  defp optional_sleep(nil, _timezone), do: {:ok, []}

  defp optional_sleep(sleep, timezone) do
    case sleep_object(sleep, timezone) do
      {:ok, object} -> {:ok, [object]}
      error -> error
    end
  end

  defp mapping_dependencies(cycle, recovery, sleep, opts) do
    connection_id = opts[:connection_id]

    cond do
      not is_map(cycle) ->
        {:ok, {recovery, sleep}}

      not is_binary(connection_id) or connection_id == "" ->
        {:ok, {recovery, sleep}}

      true ->
        with {:ok, mapping_recovery} <-
               mapping_recovery(connection_id, cycle["id"], recovery),
             {:ok, mapping_sleep} <- mapping_sleep(connection_id, mapping_recovery, sleep) do
          {:ok, {mapping_recovery, mapping_sleep}}
        end
    end
  end

  defp mapping_recovery(_connection_id, _cycle_id, recovery) when is_map(recovery),
    do: {:ok, recovery}

  defp mapping_recovery(connection_id, cycle_id, nil) do
    with {:ok, cycle_id} <- external_id(cycle_id) do
      load_current_envelope(
        """
        SELECT so.envelope_json
        FROM health_source_objects so
        JOIN health_source_instances si ON si.id = so.source_instance_id
        WHERE si.connector = 'whoop' AND si.connection_id = ?
          AND so.resource_kind = 'whoop.recovery' AND so.external_id = ?
          AND so.operation = 'upsert' AND so.is_current = 1
        LIMIT 1
        """,
        [connection_id, cycle_id]
      )
    end
  end

  defp mapping_sleep(_connection_id, nil, _sleep), do: {:ok, nil}

  defp mapping_sleep(_connection_id, recovery, %{"id" => sleep_id} = sleep) do
    if same_external_id?(recovery["sleep_id"], sleep_id), do: {:ok, sleep}, else: {:ok, nil}
  end

  defp mapping_sleep(connection_id, recovery, nil) do
    case external_id_value(recovery["sleep_id"]) do
      "" ->
        {:ok, nil}

      sleep_id ->
        load_current_envelope(
          """
          SELECT so.envelope_json
          FROM health_source_objects so
          JOIN health_source_instances si ON si.id = so.source_instance_id
          WHERE si.connector = 'whoop' AND si.connection_id = ?
            AND so.resource_kind = 'whoop.sleep' AND so.external_id = ?
            AND so.operation = 'upsert' AND so.is_current = 1
          LIMIT 1
          """,
          [connection_id, sleep_id]
        )
    end
  end

  defp load_current_envelope(sql, params) do
    case Repo.query!(sql, params).rows do
      [[envelope_json]] ->
        case Jason.decode(envelope_json) do
          {:ok, %{"payload" => payload}} when is_map(payload) -> {:ok, payload}
          _ -> {:error, "stored_envelope_decode_failed"}
        end

      [] ->
        {:ok, nil}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  defp same_external_id?(left, right) do
    left != nil and right != nil and external_id_value(left) == external_id_value(right)
  end

  defp validate_cycle_recovery(_cycle, nil), do: :ok
  defp validate_cycle_recovery(nil, _recovery), do: :ok

  defp validate_cycle_recovery(cycle, recovery) do
    if same_external_id?(cycle["id"], recovery["cycle_id"]),
      do: :ok,
      else: {:error, "recovery_cycle_mismatch"}
  end

  defp external_id_value(value) when is_binary(value), do: value
  defp external_id_value(value) when is_integer(value), do: Integer.to_string(value)
  defp external_id_value(_value), do: ""

  defp score_state(%{"score_state" => "SCORED"}), do: "available"
  defp score_state(%{"score_state" => "PENDING_SCORE"}), do: "pending"
  defp score_state(%{"score_state" => "UNSCORABLE"}), do: "unscorable"
  defp score_state(_), do: "unknown"

  defp recovery_state(%{"score" => %{"user_calibrating" => true}}), do: "calibrating"
  defp recovery_state(recovery), do: score_state(recovery)

  defp workout_completeness(workout) do
    percent = get_in(workout, ["score", "percent_recorded"])

    cond do
      score_state(workout) != "available" -> "unknown"
      is_number(percent) and percent < 100 -> "partial"
      true -> "complete"
    end
  end

  defp cycle_completeness(cycle) do
    cond do
      score_state(cycle) != "available" -> "unknown"
      is_nil(cycle["end"]) -> "partial"
      true -> "complete"
    end
  end

  defp map_score(%{"score" => score}) when is_map(score), do: score
  defp map_score(_), do: %{}

  defp available_score(payload) do
    if score_state(payload) == "available", do: map_score(payload), else: %{}
  end

  defp provider_revision(%{"updated_at" => revision}) when is_binary(revision),
    do: String.slice(revision, 0, 256)

  defp provider_revision(_), do: nil

  defp idempotency_key(objects) do
    digest =
      Enum.map(objects, &Map.delete(&1, "revision"))
      |> CanonicalHash.sha256()

    "whoop:#{digest}"
  end

  defp external_id(value) when is_binary(value) and value != "", do: {:ok, value}
  defp external_id(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp external_id(_), do: {:error, "missing_external_id"}

  defp strict_interval(started_at, ended_at) do
    if valid_interval?(started_at, ended_at),
      do: {:ok, started_at, ended_at},
      else: {:error, "invalid_interval"}
  end

  defp optional_interval(started_at, ended_at) do
    if valid_interval?(started_at, ended_at), do: {started_at, ended_at}, else: {nil, nil}
  end

  defp sleep_interval(sleep) when is_map(sleep),
    do: optional_interval(sleep["start"], sleep["end"])

  defp sleep_interval(_), do: {nil, nil}

  defp valid_interval?(started_at, ended_at)
       when is_binary(started_at) and is_binary(ended_at) do
    with {:ok, start, _} <- DateTime.from_iso8601(started_at),
         {:ok, stop, _} <- DateTime.from_iso8601(ended_at) do
      DateTime.compare(start, stop) == :lt
    else
      _ -> false
    end
  end

  defp valid_interval?(_, _), do: false

  defp local_date(iso, timezone) do
    with {:ok, datetime, _} <- DateTime.from_iso8601(iso),
         {:ok, local} <- DateTime.shift_zone(datetime, timezone) do
      {:ok, local |> DateTime.to_date() |> Date.to_iso8601()}
    else
      _ -> {:error, "invalid_local_date"}
    end
  end

  defp wake_date(cycle, sleep, timezone) do
    case WakeDate.from_payload(cycle, eligible_wake_sleep(sleep), timezone) do
      date when is_binary(date) -> {:ok, date}
      _ -> {:error, "invalid_wake_date"}
    end
  end

  defp eligible_wake_sleep(%{"nap" => true}), do: nil
  defp eligible_wake_sleep(%{"score_state" => "SCORED"} = sleep), do: sleep
  defp eligible_wake_sleep(_), do: nil

  defp eligible_joined_sleep(%{"score_state" => "SCORED"}, sleep),
    do: eligible_wake_sleep(sleep)

  defp eligible_joined_sleep(_recovery, _sleep), do: nil

  defp cycle_revision_inputs(nil), do: %{"wake_sleep" => nil}

  defp cycle_revision_inputs(sleep) do
    %{
      "wake_sleep" => Map.take(sleep, ~w(id end))
    }
  end

  defp recovery_date(cycle, sleep, recovery, timezone) do
    cond do
      is_map(cycle) -> wake_date(cycle, sleep, timezone)
      is_map(sleep) and is_binary(sleep["end"]) -> local_date(sleep["end"], timezone)
      is_binary(recovery["created_at"]) -> local_date(recovery["created_at"], timezone)
      true -> {:error, "invalid_recovery_date"}
    end
  end

  defp numeric(value) when is_integer(value) or is_float(value), do: value
  defp numeric(_), do: nil

  defp kcal(value) when is_number(value), do: value / @kj_per_kcal
  defp kcal(_), do: nil

  defp percentage_ratio(value) when is_number(value), do: value / 100
  defp percentage_ratio(_), do: nil

  defp millis_to_minutes(value) when is_number(value), do: value / 60_000
  defp millis_to_minutes(_), do: nil

  defp sleep_minutes(stage) do
    values =
      Enum.map(
        ~w(total_light_sleep_time_milli total_slow_wave_sleep_time_milli total_rem_sleep_time_milli),
        &stage[&1]
      )

    if Enum.all?(values, &is_number/1), do: Enum.sum(values) / 60_000, else: nil
  end

  defp decode_raw(value) when is_map(value), do: {:ok, value}

  defp decode_raw(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, "invalid_raw_payload"}
    end
  end

  defp decode_raw(_), do: {:error, "invalid_raw_payload"}

  defp strip_prefix(value, prefix) when is_binary(value) do
    if String.starts_with?(value, prefix), do: String.replace_prefix(value, prefix, ""), else: nil
  end

  defp strip_prefix(_, _), do: nil
end
