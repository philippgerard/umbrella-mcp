defmodule Mcp.Health.AppleHealth.Normalizer do
  @moduledoc """
  Converts the versioned Apple Health companion contract into Health evidence.

  The companion contract uses HealthKit object UUIDs. Quantity samples remain
  immutable revision 1 objects. Workout and sleep exports are derived
  composites: the companion supplies the last server revision it observed as
  `base_revision`, while the server owns and allocates the next revision.
  Explicit HealthKit deletions are terminal for the UUID.
  """

  alias Mcp.Health.{CanonicalHash, MetricCatalog}

  @mapping_version 1
  @max_records 500
  @max_segments 500
  @max_workout_activities 3_000
  @max_abs_numeric 1_000_000_000_000
  @max_legacy_quantity_count 2_147_483_647
  @max_quantity_count 9_223_372_036_854_775_807
  @max_sync_version 2_147_483_647
  @max_base_revision 2_147_483_646
  @max_quantity_series_points 5_000
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
  @identifier ~r/\A[A-Za-z][A-Za-z0-9._-]*\z/

  @quantity_fields_v1 ~w(kind uuid type value unit count start_at end_at source device metadata)
  @quantity_fields_v2 @quantity_fields_v1 ++ ["series"]
  @quantity_fields_v3 @quantity_fields_v1 ++ ["series_ref"]
  @quantity_series_fields ~w(value start_at end_at)
  @quantity_series_ref_fields ~w(protocol)
  @quantity_series_manifest_fields ~w(protocol point_count chunk_count transport_count series_hash)
  @sha256 ~r/\A[0-9a-f]{64}\z/
  @workout_fields ~w(
    kind uuid activity_type start_at end_at source device metadata statistics_source
    activities total_energy total_distance base_revision
  )
  @workout_activity_fields ~w(uuid activity_type start_at end_at)
  @sleep_fields ~w(
    kind uuid anchor_value start_at end_at timezone source device metadata segments base_revision
  )
  @sleep_sample_fields ~w(kind uuid value start_at end_at source device metadata)
  @deleted_fields ~w(kind uuid object_kind)
  @source_fields ~w(bundle_id version product_type os_version)
  @device_fields ~w(
    local_identifier udi_device_identifier manufacturer model hardware_version firmware_version
    software_version
  )
  @metadata_fields_v1 ~w(
    sync_identifier sync_version external_uuid was_user_entered time_zone
  )
  @metadata_fields_v2 @metadata_fields_v1 ++ ["raw_time_zone"]
  @segment_fields ~w(uuid value start_at end_at source device)
  @total_fields ~w(value unit)

  @quantity_mappings %{
    "HKQuantityTypeIdentifierHeartRate" => %{
      metric_id: "heart_rate.sample",
      input_unit: "count/min",
      unit: "bpm",
      method: :sample_method
    },
    "HKQuantityTypeIdentifierBodyMass" => %{
      metric_id: "body.weight",
      input_unit: "kg",
      unit: "kg",
      method: :sample_method
    },
    "HKQuantityTypeIdentifierHeartRateVariabilitySDNN" => %{
      metric_id: "hrv.sdnn",
      input_unit: "ms",
      unit: "ms",
      method: "sdnn"
    }
  }

  @workout_types %{
    "HKWorkoutActivityTypeWalking" => "walking",
    "HKWorkoutActivityTypeRunning" => "running",
    "HKWorkoutActivityTypeCycling" => "cycling",
    "HKWorkoutActivityTypeSwimming" => "swimming",
    "HKWorkoutActivityTypeHiking" => "hiking",
    "HKWorkoutActivityTypeRowing" => "rowing",
    "HKWorkoutActivityTypeElliptical" => "elliptical",
    "HKWorkoutActivityTypeYoga" => "yoga",
    "HKWorkoutActivityTypeTraditionalStrengthTraining" => "strength",
    "HKWorkoutActivityTypeFunctionalStrengthTraining" => "strength",
    "HKWorkoutActivityTypeHighIntensityIntervalTraining" => "hiit",
    "HKWorkoutActivityTypeCoreTraining" => "strength",
    "HKWorkoutActivityTypeFlexibility" => "mobility",
    "HKWorkoutActivityTypeOther" => "other"
  }

  @sleep_stages %{
    "HKCategoryValueSleepAnalysisAwake" => "awake",
    "HKCategoryValueSleepAnalysisAsleep" => "asleep_unspecified",
    "HKCategoryValueSleepAnalysisAsleepUnspecified" => "asleep_unspecified",
    "HKCategoryValueSleepAnalysisAsleepCore" => "core",
    "HKCategoryValueSleepAnalysisAsleepDeep" => "deep",
    "HKCategoryValueSleepAnalysisAsleepREM" => "rem"
  }

  def mapping_version, do: @mapping_version
  def max_records, do: @max_records

  @doc """
  Controlled catalog mapping for one HealthKit quantity type identifier.

  Read paths use this to label retained evidence with a cataloged metric without
  reaching into the raw envelope. An unmapped type returns `:error`; it stays
  evidence and never becomes an arbitrary metric.
  """
  def quantity_mapping(type) when is_binary(type) do
    case Map.fetch(@quantity_mappings, type) do
      {:ok, mapping} -> {:ok, %{metric_id: mapping.metric_id, unit: mapping.unit}}
      :error -> :error
    end
  end

  def quantity_mapping(_type), do: :error

  @doc """
  Controlled label for one raw HealthKit sleep-analysis category value.

  Returns `{label, unmapped_count}`. A syntactically valid but unknown category
  becomes `"unmapped"` and is never guessed to be asleep.
  """
  def sleep_sample_label(value) do
    case raw_sleep_label(value) do
      {:ok, label, unmapped} -> {label, unmapped}
      _ -> {"unmapped", 1}
    end
  end

  @doc """
  The opaque producer slug a HealthKit bundle id maps to.

  Exposed so a declared origin mapping derives the same digest the ingest path
  already wrote, without duplicating the hashing rule.
  """
  def producer_for(bundle_id) when is_binary(bundle_id) and bundle_id != "",
    do: {:ok, producer(bundle_id)}

  def producer_for(_bundle_id), do: :error

  def normalize_records(records, schema_version \\ 1)

  def normalize_records(_records, schema_version) when schema_version not in [1, 2, 3],
    do: {:error, "unsupported_apple_health_schema"}

  def normalize_records(records, schema_version)
      when is_list(records) and records != [] and length(records) <= @max_records do
    with {:ok, objects} <- map_ok(records, &normalize_record(&1, schema_version)),
         true <- unique_object_identities?(objects) do
      {:ok, objects}
    else
      false -> {:error, "duplicate_record_identity"}
      {:error, _reason} = error -> error
    end
  end

  def normalize_records(_records, _schema_version), do: {:error, "invalid_record_count"}

  def normalize_record(record, schema_version \\ 1)

  def normalize_record(%{"kind" => "quantity"} = record, schema_version),
    do: quantity_object(record, schema_version)

  def normalize_record(%{"kind" => "workout"} = record, schema_version),
    do: workout_object(record, schema_version)

  def normalize_record(%{"kind" => "sleep_sample"} = record, schema_version)
      when schema_version in [2, 3],
      do: sleep_sample_object(record)

  def normalize_record(%{"kind" => "sleep_session"} = record, schema_version),
    do: sleep_object(record, schema_version)

  def normalize_record(%{"kind" => "deleted"} = record, schema_version),
    do: tombstone_object(record, schema_version)

  def normalize_record(_record, _schema_version), do: {:error, "invalid_record_kind"}

  @doc false
  def quantity_series_header(%{"kind" => "quantity"} = record) do
    with :ok <- exact_fields(record, @quantity_fields_v3),
         count when is_integer(count) and count > 1 <- record["count"],
         :ok <- quantity_series_wire_ref(record["series_ref"]),
         enriched =
           Map.put(record, "series_ref", %{
             "protocol" => "chunked-v1",
             "point_count" => count,
             "chunk_count" => 1,
             "transport_count" => 1,
             "series_hash" => String.duplicate("0", 64)
           }),
         {:ok, object} <- quantity_object(enriched, 3),
         nonnegative_values? = Map.has_key?(@quantity_mappings, record["type"]),
         true <- not nonnegative_values? or object["payload"]["value"] >= 0,
         {:ok, started_at, _offset} <- DateTime.from_iso8601(object["started_at"]),
         {:ok, ended_at, _offset} <- DateTime.from_iso8601(object["ended_at"]) do
      evidence =
        object
        |> update_in(["payload"], &Map.delete(&1, "series_manifest"))
        |> update_in(["payload", "metadata"], &Map.delete(&1, "raw_time_zone"))
        |> Map.take(~w(
          resource_kind external_id provider_revision operation producer device_id
          device_model lineage_key started_at ended_at timezone payload revision_inputs
        ))

      {:ok,
       %{
         external_id: object["external_id"],
         header_hash: CanonicalHash.sha256(evidence),
         expected_point_count: count,
         started_at: started_at,
         ended_at: ended_at,
         nonnegative_values?: nonnegative_values?
       }}
    else
      {:error, _reason} = error -> error
      _ -> {:error, "invalid_quantity_series_header"}
    end
  end

  def quantity_series_header(_record), do: {:error, "invalid_quantity_series_header"}

  @doc false
  def normalize_quantity_series_chunk(header, points)
      when is_map(header) and is_list(points) and points != [] do
    parent_interval = %{started: header.started_at, ended: header.ended_at}

    with {:ok, normalized} <- map_ok(points, &quantity_series_point/1),
         true <- contained_series?(normalized, parent_interval),
         true <- ordered_series?(normalized),
         true <-
           not header.nonnegative_values? or Enum.all?(normalized, &(&1["value"] >= 0)) do
      {:ok, normalized}
    else
      _ -> {:error, "invalid_quantity_series_chunk"}
    end
  end

  def normalize_quantity_series_chunk(_header, _points),
    do: {:error, "invalid_quantity_series_chunk"}

  defp quantity_object(record, schema_version) do
    with :ok <- exact_fields(record, quantity_fields(schema_version)),
         {:ok, uuid} <- uuid(record["uuid"]),
         :ok <- identifier(record["type"], 160),
         :ok <- finite_number(record["value"]),
         :ok <- positive_count(record["count"], schema_version),
         :ok <- bounded_string(record["unit"], 40),
         {:ok, source} <- source(record["source"]),
         {:ok, metadata} <- metadata(record["metadata"], schema_version),
         {:ok, device} <- device(record["device"], source),
         {:ok, interval} <- sample_interval(record["start_at"], record["end_at"]),
         {:ok, series} <- quantity_series(record, interval, schema_version),
         :ok <- optional_timezone_matches(metadata["time_zone"], interval),
         {:ok, interval} <- localize_interval(interval, metadata["time_zone"]),
         {:ok, observation, unmapped_count} <-
           quantity_observation(record, metadata, device, interval) do
      payload =
        base_payload("quantity", uuid, source, device.payload, metadata)
        |> Map.merge(%{
          "type" => record["type"],
          "value" => record["value"],
          "unit" => record["unit"],
          "count" => record["count"],
          "start_at" => interval.started_at,
          "end_at" => interval.ended_at,
          "local_date" => interval.local_date
        })

      {:ok,
       base_object(
         "apple_health.quantity_sample",
         uuid,
         source,
         device,
         metadata,
         record["type"],
         interval,
         payload,
         List.wrap(observation),
         [],
         unmapped_count,
         1
       )
       |> Map.put("revision_mode", "immutable")
       |> maybe_put_quantity_series(schema_version, series)}
    end
  end

  defp quantity_fields(1), do: @quantity_fields_v1
  defp quantity_fields(2), do: @quantity_fields_v2
  defp quantity_fields(3), do: @quantity_fields_v3

  defp maybe_put_quantity_series(object, 1, _series), do: object
  defp maybe_put_quantity_series(object, 2, nil), do: object

  defp maybe_put_quantity_series(object, 2, series) do
    object
    |> put_in(["payload", "series"], series)
    |> Map.update!("mapping_version", fn
      1 -> 2
      2 -> 3
    end)
  end

  defp maybe_put_quantity_series(object, 3, nil), do: object

  defp maybe_put_quantity_series(object, 3, manifest) do
    object
    |> put_in(["payload", "series_manifest"], manifest)
    |> Map.update!("mapping_version", &(&1 + 2))
  end

  defp quantity_series(%{"count" => 1, "series" => nil}, _parent_interval, 2),
    do: {:ok, nil}

  defp quantity_series(%{"count" => 1} = record, _parent_interval, 2) do
    if Map.has_key?(record, "series"),
      do: {:error, "invalid_quantity_series"},
      else: {:ok, nil}
  end

  defp quantity_series(%{"count" => count, "series" => series} = record, parent_interval, 2)
       when is_integer(count) and count > 1 and is_list(series) and length(series) == count and
              length(series) <= @max_quantity_series_points do
    with {:ok, normalized} <- map_ok(series, &quantity_series_point/1),
         true <- contained_series?(normalized, parent_interval),
         true <- ordered_series?(normalized),
         true <- valid_quantity_series_values?(record, normalized) do
      {:ok, normalized}
    else
      _ -> {:error, "invalid_quantity_series"}
    end
  end

  defp quantity_series(%{"count" => count, "series" => _series}, _parent_interval, 2)
       when is_integer(count) and count > 1,
       do: {:error, "invalid_quantity_series"}

  defp quantity_series(%{"count" => count}, _parent_interval, 2)
       when is_integer(count) and count > 1,
       do: {:error, "missing_quantity_series"}

  defp quantity_series(_record, _parent_interval, 2),
    do: {:error, "invalid_quantity_series"}

  defp quantity_series(_record, _parent_interval, 1), do: {:ok, nil}

  defp quantity_series(%{"count" => 1, "series_ref" => nil}, _parent_interval, 3),
    do: {:ok, nil}

  defp quantity_series(%{"count" => 1} = record, _parent_interval, 3) do
    if Map.has_key?(record, "series_ref"),
      do: {:error, "invalid_quantity_series"},
      else: {:ok, nil}
  end

  defp quantity_series(%{"count" => count, "series_ref" => manifest}, _parent_interval, 3)
       when is_integer(count) and count > 1 and is_map(manifest) do
    with :ok <- exact_fields(manifest, @quantity_series_manifest_fields),
         true <- manifest["protocol"] == "chunked-v1",
         true <- manifest["point_count"] == count,
         true <- is_integer(manifest["chunk_count"]) and manifest["chunk_count"] > 0,
         true <- is_integer(manifest["transport_count"]) and manifest["transport_count"] > 0,
         true <-
           is_binary(manifest["series_hash"]) and Regex.match?(@sha256, manifest["series_hash"]) do
      {:ok, manifest}
    else
      _ -> {:error, "invalid_quantity_series_manifest"}
    end
  end

  defp quantity_series(%{"count" => count}, _parent_interval, 3)
       when is_integer(count) and count > 1,
       do: {:error, "missing_quantity_series"}

  defp quantity_series(_record, _parent_interval, 3),
    do: {:error, "invalid_quantity_series"}

  defp quantity_series_wire_ref(series_ref) when is_map(series_ref) do
    with :ok <- exact_fields(series_ref, @quantity_series_ref_fields),
         true <- series_ref["protocol"] == "chunked-v1" do
      :ok
    else
      _ -> {:error, "invalid_quantity_series_reference"}
    end
  end

  defp quantity_series_wire_ref(_series_ref),
    do: {:error, "invalid_quantity_series_reference"}

  defp quantity_series_point(point) when is_map(point) do
    with :ok <- exact_fields(point, @quantity_series_fields),
         :ok <- finite_number(point["value"]),
         {:ok, interval} <- sample_interval(point["start_at"], point["end_at"]) do
      {:ok,
       %{
         "value" => point["value"],
         "start_at" => interval.started_at,
         "end_at" => interval.ended_at
       }}
    else
      _ -> {:error, "invalid_quantity_series_point"}
    end
  end

  defp quantity_series_point(_point), do: {:error, "invalid_quantity_series_point"}

  defp contained_series?(points, parent_interval) do
    Enum.all?(points, fn point ->
      {:ok, started_at, _offset} = DateTime.from_iso8601(point["start_at"])
      {:ok, ended_at, _offset} = DateTime.from_iso8601(point["end_at"])

      DateTime.compare(started_at, parent_interval.started) in [:eq, :gt] and
        DateTime.compare(ended_at, parent_interval.ended) in [:eq, :lt]
    end)
  end

  defp ordered_series?(points) do
    points
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [first, second] ->
      {:ok, first_started, _offset} = DateTime.from_iso8601(first["start_at"])
      {:ok, second_started, _offset} = DateTime.from_iso8601(second["start_at"])
      DateTime.compare(first_started, second_started) in [:lt, :eq]
    end)
  end

  defp valid_quantity_series_values?(record, points) do
    case Map.fetch(@quantity_mappings, record["type"]) do
      {:ok, _mapping} ->
        record["value"] >= 0 and Enum.all?(points, &(&1["value"] >= 0))

      :error ->
        true
    end
  end

  defp workout_object(record, schema_version) do
    with :ok <- exact_fields(record, @workout_fields),
         {:ok, uuid} <- uuid(record["uuid"]),
         :ok <- base_revision(record["base_revision"]),
         :ok <- identifier(record["activity_type"], 160),
         {:ok, source} <- source(record["source"]),
         {:ok, metadata} <- metadata(record["metadata"], schema_version),
         {:ok, device} <- device(record["device"], source),
         {:ok, interval} <- strict_interval(record["start_at"], record["end_at"]),
         :ok <- optional_timezone_matches(metadata["time_zone"], interval),
         {:ok, interval} <- localize_interval(interval, metadata["time_zone"]),
         :ok <- workout_statistics_source(record["statistics_source"], schema_version),
         {:ok, activities} <-
           workout_activities(record["activities"], interval, metadata["time_zone"]),
         {:ok, energy} <- total(record["total_energy"], "kcal"),
         {:ok, distance} <- total(record["total_distance"], "m"),
         :ok <-
           workout_statistics_consistency(record["statistics_source"], energy, distance) do
      {canonical_type, type_unmapped} =
        workout_type(record["activity_type"], activities)

      with {:ok, observations, sessions, projection_unmapped} <-
             workout_projection(record, interval, canonical_type, energy, distance) do
        payload =
          base_payload("workout", uuid, source, device.payload, metadata)
          |> Map.merge(%{
            "activity_type" => record["activity_type"],
            "start_at" => interval.started_at,
            "end_at" => interval.ended_at,
            "local_date" => interval.local_date,
            "statistics_source" => record["statistics_source"],
            "activities" => activities,
            "total_energy" => canonical_total(energy, "kcal"),
            "total_distance" => canonical_total(distance, "m")
          })

        {:ok,
         base_object(
           "apple_health.workout",
           uuid,
           source,
           device,
           metadata,
           record["activity_type"],
           interval,
           payload,
           observations,
           sessions,
           type_unmapped + projection_unmapped,
           1
         )
         |> Map.put("base_revision", record["base_revision"])}
      else
        _ -> {:error, "invalid_workout"}
      end
    end
  end

  defp workout_projection(
         _record,
         %{timezone_known: false},
         _canonical_type,
         _energy,
         _distance
       ),
       do: {:ok, [], [], 1}

  defp workout_projection(record, interval, canonical_type, energy, distance) do
    observations =
      []
      |> add_session_observation(
        energy,
        "active_energy",
        "activity.active_energy",
        "kcal",
        interval
      )
      |> add_session_observation(
        distance,
        "distance",
        "activity.distance",
        "m",
        interval
      )

    session = %{
      "key" => "workout",
      "session_kind" => "workout",
      "canonical_type" => canonical_type,
      "provider_type" => record["activity_type"],
      "started_at" => interval.started_at,
      "ended_at" => interval.ended_at,
      "local_date" => interval.local_date,
      "time_semantics" => "session",
      "completeness" => "unknown",
      "segments" => []
    }

    with {:ok, _session} <- MetricCatalog.validate_session(session),
         :ok <- validate_observations(observations) do
      {:ok, observations, [session], 0}
    else
      _ -> {:error, "invalid_workout"}
    end
  end

  defp workout_activities(activities, parent_interval, timezone)
       when is_list(activities) and activities != [] and
              length(activities) <= @max_workout_activities do
    with {:ok, normalized} <- map_ok(activities, &workout_activity(&1, timezone)),
         true <- unique_values?(normalized, "uuid"),
         true <- valid_workout_activity_intervals?(normalized, parent_interval) do
      {:ok, normalized}
    else
      _ -> {:error, "invalid_workout_activities"}
    end
  end

  defp workout_activities(_activities, _parent_interval, _timezone),
    do: {:error, "invalid_workout_activities"}

  defp workout_activity(activity, timezone) when is_map(activity) do
    with :ok <- exact_fields(activity, @workout_activity_fields),
         {:ok, uuid} <- uuid(activity["uuid"]),
         :ok <- identifier(activity["activity_type"], 160),
         {:ok, interval} <- sample_interval(activity["start_at"], activity["end_at"]),
         :ok <- optional_timezone_matches(timezone, interval) do
      {:ok,
       %{
         "uuid" => uuid,
         "activity_type" => activity["activity_type"],
         "started_at" => interval.started_at,
         "ended_at" => interval.ended_at
       }}
    else
      _ -> {:error, "invalid_workout_activity"}
    end
  end

  defp workout_activity(_activity, _timezone), do: {:error, "invalid_workout_activity"}

  defp sleep_object(record, schema_version) do
    with :ok <- exact_fields(record, @sleep_fields),
         {:ok, uuid} <- uuid(record["uuid"]),
         :ok <- base_revision(record["base_revision"]),
         :ok <- sleep_anchor_value(record["anchor_value"]),
         {:ok, timezone} <- timezone(record["timezone"]),
         {:ok, source} <- source(record["source"]),
         {:ok, metadata} <- metadata(record["metadata"], schema_version),
         :ok <- matching_sleep_timezone(metadata["time_zone"], timezone),
         {:ok, device} <- device(record["device"], source),
         {:ok, interval} <- strict_interval(record["start_at"], record["end_at"]),
         :ok <- timezone_matches(timezone, interval),
         {:ok, segments} <- sleep_segments(record["segments"], timezone, source, device),
         {:ok, object} <-
           build_sleep_object(
             record,
             uuid,
             timezone,
             source,
             metadata,
             device,
             interval,
             segments,
             schema_version
           ) do
      {:ok, object}
    end
  end

  defp sleep_sample_object(record) do
    with :ok <- exact_fields(record, @sleep_sample_fields),
         {:ok, uuid} <- uuid(record["uuid"]),
         {:ok, _canonical_label, unmapped_count} <- raw_sleep_label(record["value"]),
         {:ok, source} <- source(record["source"]),
         {:ok, metadata} <- metadata(record["metadata"], 2),
         {:ok, device} <- device(record["device"], source),
         {:ok, interval} <- strict_interval(record["start_at"], record["end_at"]),
         :ok <- optional_timezone_matches(metadata["time_zone"], interval),
         {:ok, interval} <- localize_interval(interval, metadata["time_zone"]) do
      interval = %{interval | time_semantics: "interval"}

      payload =
        base_payload("sleep_sample", uuid, source, device.payload, metadata)
        |> Map.merge(%{
          "value" => record["value"],
          "start_at" => interval.started_at,
          "end_at" => interval.ended_at,
          "local_date" => interval.local_date
        })

      {:ok,
       base_object(
         "apple_health.sleep_sample",
         uuid,
         source,
         device,
         metadata,
         "HKCategoryTypeIdentifierSleepAnalysis",
         interval,
         payload,
         [],
         [],
         unmapped_count,
         1,
         metadata["time_zone"]
       )
       |> Map.put("revision_mode", "immutable")}
    end
  end

  defp build_sleep_object(
         record,
         uuid,
         timezone,
         source,
         metadata,
         device,
         interval,
         segments,
         schema_version
       ) do
    wake_date = sleep_day(interval.ended, timezone)
    sleep_interval = %{interval | local_date: wake_date, time_semantics: "sleep_day"}

    sleep_minutes =
      segments
      |> Enum.reject(&(&1["canonical_label"] == "awake"))
      |> Enum.reduce(0.0, &(duration_minutes(&1["started_at"], &1["ended_at"]) + &2))

    in_bed_minutes = duration_minutes(interval.started_at, interval.ended_at)
    unmapped_count = Enum.count(segments, &(&1["canonical_label"] == "unmapped"))

    observations =
      [
        sleep_observation(
          "in_bed_duration",
          "sleep.in_bed_duration",
          in_bed_minutes,
          sleep_interval
        )
      ]
      |> add_sleep_totals(
        segments,
        sleep_minutes,
        in_bed_minutes,
        sleep_interval,
        interval,
        unmapped_count
      )

    session = %{
      "key" => "sleep",
      "session_kind" => "sleep",
      "canonical_type" => "sleep",
      "provider_type" => "healthkit_sleep_analysis",
      "started_at" => interval.started_at,
      "ended_at" => interval.ended_at,
      "local_date" => wake_date,
      "time_semantics" => "sleep_day",
      "completeness" => "partial",
      "segments" => segments
    }

    with {:ok, _session} <- MetricCatalog.validate_session(session, timezone),
         :ok <- validate_observations(observations) do
      payload =
        base_payload("sleep_session", uuid, source, device.payload, metadata)
        |> Map.merge(%{
          "anchor_value" => record["anchor_value"],
          "timezone" => timezone,
          "start_at" => interval.started_at,
          "end_at" => interval.ended_at,
          "local_date" => session["local_date"],
          "segments" =>
            Enum.map(segments, fn segment ->
              sleep_payload_segment(segment, schema_version)
            end)
        })

      {:ok,
       base_object(
         "apple_health.sleep_session",
         uuid,
         source,
         device,
         metadata,
         "HKCategoryTypeIdentifierSleepAnalysis",
         sleep_interval,
         payload,
         observations,
         [session],
         unmapped_count,
         1,
         timezone
       )
       |> bump_mapping_version(if(schema_version in [2, 3], do: 1, else: 0))
       |> Map.put("base_revision", record["base_revision"])}
    else
      _ -> {:error, "invalid_sleep_session"}
    end
  end

  defp sleep_payload_segment(segment, 1),
    do: Map.take(segment, ~w(key provider_label canonical_label started_at ended_at))

  defp sleep_payload_segment(segment, schema_version) when schema_version in [2, 3],
    do: Map.take(segment, ~w(key provider_label started_at ended_at))

  defp bump_mapping_version(object, 0), do: object

  defp bump_mapping_version(object, increment) when is_integer(increment) and increment > 0,
    do: Map.update!(object, "mapping_version", &(&1 + increment))

  defp tombstone_object(record, schema_version) do
    with :ok <- exact_fields(record, @deleted_fields),
         {:ok, uuid} <- uuid(record["uuid"]),
         {:ok, resource_kind} <- deleted_resource_kind(record["object_kind"], schema_version) do
      {:ok,
       %{
         "resource_kind" => resource_kind,
         "external_id" => uuid,
         "revision" => 1,
         "revision_mode" => "content",
         "mapping_version" => @mapping_version,
         "operation" => "delete",
         "provider_revision" => nil
       }}
    else
      _ -> {:error, "invalid_tombstone"}
    end
  end

  defp quantity_observation(record, metadata, device, interval) do
    case Map.get(@quantity_mappings, record["type"]) do
      nil ->
        {:ok, nil, 1}

      mapping ->
        cond do
          record["unit"] != mapping.input_unit ->
            {:error, "invalid_quantity_unit"}

          record["count"] > 1 ->
            {:ok, nil, 1}

          interval.timezone_known == false ->
            {:ok, nil, 1}

          mapping.method == :sample_method and metadata["was_user_entered"] != true and
              device.present? == false ->
            {:ok, nil, 1}

          true ->
            method =
              case mapping.method do
                :sample_method ->
                  if(metadata["was_user_entered"] == true,
                    do: "manual",
                    else: "device_sample"
                  )

                method ->
                  method
              end

            observation = %{
              "key" => "value",
              "metric_id" => mapping.metric_id,
              "value" => record["value"],
              "unit" => mapping.unit,
              "method" => method,
              "started_at" => interval.started_at,
              "ended_at" => interval.ended_at,
              "local_date" => interval.local_date,
              "time_semantics" => interval.time_semantics,
              "completeness" => "unknown"
            }

            case MetricCatalog.validate_observation(observation) do
              {:ok, _observation} -> {:ok, observation, 0}
              _ -> {:error, "invalid_quantity_value"}
            end
        end
    end
  end

  defp add_session_observation(observations, nil, _key, _metric, _unit, _interval),
    do: observations

  defp add_session_observation(observations, value, key, metric, unit, interval) do
    observations ++
      [
        %{
          "key" => key,
          "metric_id" => metric,
          "value" => value,
          "unit" => unit,
          "method" => "workout_sum",
          "started_at" => interval.started_at,
          "ended_at" => interval.ended_at,
          "local_date" => interval.local_date,
          "time_semantics" => "session",
          "completeness" => "unknown"
        }
      ]
  end

  defp add_sleep_totals(
         observations,
         segments,
         sleep_minutes,
         in_bed_minutes,
         projection_interval,
         session_interval,
         unmapped_count
       ) do
    if unmapped_count == 0 and full_interval_coverage?(segments, session_interval) do
      observations ++
        [
          sleep_observation(
            "sleep_duration",
            "sleep.duration",
            sleep_minutes,
            projection_interval
          ),
          sleep_observation(
            "sleep_efficiency",
            "sleep.efficiency",
            sleep_minutes / in_bed_minutes,
            projection_interval
          )
        ]
    else
      observations
    end
  end

  defp full_interval_coverage?([], _session_interval), do: false

  defp full_interval_coverage?(segments, session_interval) do
    intervals =
      segments
      |> Enum.map(fn segment ->
        {:ok, started_at, _offset} = DateTime.from_iso8601(segment["started_at"])
        {:ok, ended_at, _offset} = DateTime.from_iso8601(segment["ended_at"])
        {started_at, ended_at}
      end)
      |> Enum.sort_by(fn {started_at, _ended_at} ->
        DateTime.to_unix(started_at, :microsecond)
      end)

    [{first_start, _first_end} | _rest] = intervals
    {_last_start, last_end} = List.last(intervals)

    DateTime.compare(first_start, session_interval.started) == :eq and
      DateTime.compare(last_end, session_interval.ended) == :eq and
      Enum.all?(Enum.chunk_every(intervals, 2, 1, :discard), fn [
                                                                  {_start, first_end},
                                                                  {second_start, _end}
                                                                ] ->
        DateTime.compare(first_end, second_start) == :eq
      end)
  end

  defp valid_workout_activity_intervals?(activities, parent_interval) do
    intervals =
      activities
      |> Enum.map(fn activity ->
        {:ok, started_at, _offset} = DateTime.from_iso8601(activity["started_at"])
        {:ok, ended_at, _offset} = DateTime.from_iso8601(activity["ended_at"])
        {started_at, ended_at}
      end)
      |> Enum.sort_by(fn {started_at, _ended_at} ->
        DateTime.to_unix(started_at, :microsecond)
      end)

    contained? =
      Enum.all?(intervals, fn {started_at, ended_at} ->
        DateTime.compare(started_at, parent_interval.started) in [:eq, :gt] and
          DateTime.compare(ended_at, parent_interval.ended) in [:eq, :lt]
      end)

    non_overlapping? =
      Enum.all?(Enum.chunk_every(intervals, 2, 1, :discard), fn [
                                                                  {_start, first_end},
                                                                  {second_start, _end}
                                                                ] ->
        DateTime.compare(first_end, second_start) in [:lt, :eq]
      end)

    contained? and non_overlapping?
  end

  defp sleep_observation(key, metric_id, value, interval) do
    %{
      "key" => key,
      "metric_id" => metric_id,
      "value" => value,
      "unit" => if(metric_id == "sleep.efficiency", do: "ratio", else: "min"),
      "method" => "session_derived",
      "started_at" => interval.started_at,
      "ended_at" => interval.ended_at,
      "local_date" => interval.local_date,
      "time_semantics" => "sleep_day",
      "completeness" => "partial"
    }
  end

  defp sleep_segments(segments, timezone, source, device)
       when is_list(segments) and length(segments) <= @max_segments do
    map_ok(segments, &sleep_segment(&1, timezone, source, device))
  end

  defp sleep_segments(_segments, _timezone, _source, _device),
    do: {:error, "invalid_sleep_segments"}

  defp sleep_segment(segment, timezone, parent_source, parent_device) when is_map(segment) do
    with :ok <- exact_fields(segment, @segment_fields),
         {:ok, uuid} <- uuid(segment["uuid"]),
         {:ok, label} <- sleep_stage_label(segment["value"]),
         {:ok, segment_source} <- source(segment["source"]),
         {:ok, segment_device} <- device(segment["device"], segment_source),
         :ok <- same_sleep_lineage(parent_source, parent_device, segment_source, segment_device),
         {:ok, interval} <- strict_interval(segment["start_at"], segment["end_at"]),
         :ok <- timezone_matches(timezone, interval) do
      {:ok,
       %{
         "key" => uuid,
         "segment_kind" => "sleep_stage",
         "canonical_label" => label,
         "provider_label" => segment["value"],
         "started_at" => interval.started_at,
         "ended_at" => interval.ended_at
       }}
    else
      {:error, "mixed_sleep_lineage"} = error -> error
      _ -> {:error, "invalid_sleep_segment"}
    end
  end

  defp sleep_segment(_segment, _timezone, _source, _device),
    do: {:error, "invalid_sleep_segment"}

  defp sleep_stage_label("HKCategoryValueSleepAnalysisInBed"),
    do: {:error, "invalid_sleep_segment"}

  defp sleep_stage_label(value) do
    with :ok <- identifier(value, 160) do
      {:ok, Map.get(@sleep_stages, value, "unmapped")}
    end
  end

  defp raw_sleep_label("HKCategoryValueSleepAnalysisInBed"), do: {:ok, "in_bed", 0}

  defp raw_sleep_label(value) do
    with :ok <- identifier(value, 160) do
      case Map.fetch(@sleep_stages, value) do
        {:ok, label} -> {:ok, label, 0}
        :error -> {:ok, "unmapped", 1}
      end
    end
  end

  defp same_sleep_lineage(parent_source, parent_device, segment_source, segment_device) do
    if parent_source.payload == segment_source.payload and
         parent_device.id == segment_device.id and
         parent_device.payload == segment_device.payload do
      :ok
    else
      {:error, "mixed_sleep_lineage"}
    end
  end

  defp base_object(
         resource_kind,
         uuid,
         source,
         device,
         metadata,
         type_identity,
         interval,
         payload,
         observations,
         sessions,
         unmapped_count,
         revision,
         timezone \\ nil
       ) do
    %{
      "resource_kind" => resource_kind,
      "external_id" => uuid,
      "revision" => revision,
      "revision_mode" => "content",
      "provider_revision" => provider_revision(metadata),
      "mapping_version" =>
        if(Map.has_key?(metadata, "raw_time_zone"), do: 2, else: @mapping_version),
      "producer" => producer(source.bundle_id),
      "device_id" => device.id,
      "device_model" => device.model,
      "lineage_key" =>
        lineage_key(source.bundle_id, resource_kind, type_identity, uuid, metadata),
      "started_at" => interval.started_at,
      "ended_at" => interval.ended_at,
      "local_date" => interval.local_date,
      "time_semantics" => interval.time_semantics,
      "timezone" => timezone,
      "payload" => payload,
      "observations" => observations,
      "sessions" => sessions,
      "assessments" => [],
      "unmapped_count" => unmapped_count
    }
  end

  defp base_payload(kind, uuid, source, device, metadata) do
    %{
      "contract_version" => 1,
      "kind" => kind,
      "uuid" => uuid,
      "source" => source.payload,
      "device" => device,
      "metadata" => metadata
    }
  end

  defp source(source) when is_map(source) do
    with :ok <- exact_fields(source, @source_fields),
         :ok <- bundle_id(source["bundle_id"]),
         :ok <- optional_string(source["version"], 80),
         :ok <- optional_string(source["product_type"], 120),
         :ok <- optional_string(source["os_version"], 80) do
      payload =
        compact(%{
          "bundle_id" => source["bundle_id"],
          "version" => source["version"],
          "product_type" => source["product_type"],
          "os_version" => source["os_version"]
        })

      {:ok, %{bundle_id: source["bundle_id"], payload: payload}}
    else
      _ -> {:error, "invalid_source"}
    end
  end

  defp source(_source), do: {:error, "invalid_source"}

  defp device(nil, _source),
    do: {:ok, %{id: "", model: nil, payload: %{}, present?: false}}

  defp device(device, _source) when is_map(device) do
    with :ok <- exact_fields(device, @device_fields),
         :ok <- optional_string(device["local_identifier"], 256),
         :ok <- optional_string(device["udi_device_identifier"], 256),
         :ok <- optional_string(device["manufacturer"], 120),
         :ok <- optional_string(device["model"], 120),
         :ok <- optional_string(device["hardware_version"], 80),
         :ok <- optional_string(device["firmware_version"], 80),
         :ok <- optional_string(device["software_version"], 80) do
      id =
        case device["udi_device_identifier"] do
          udi when is_binary(udi) and udi != "" ->
            CanonicalHash.sha256(["apple_health_device_udi", udi])

          _local_only_or_missing ->
            ""
        end

      model = device["model"]

      present? =
        Enum.any?(Map.values(device), fn value -> is_binary(value) and value != "" end)

      payload =
        compact(%{
          "device_present" => if(present?, do: true, else: nil),
          "identity_hash" => if(id == "", do: nil, else: id),
          "manufacturer" => device["manufacturer"],
          "model" => device["model"],
          "hardware_version" => device["hardware_version"],
          "firmware_version" => device["firmware_version"],
          "software_version" => device["software_version"]
        })

      {:ok, %{id: id, model: model, payload: payload, present?: present?}}
    else
      _ -> {:error, "invalid_device"}
    end
  end

  defp device(_device, _source), do: {:error, "invalid_device"}

  defp metadata(nil, _schema_version), do: {:ok, %{}}

  defp metadata(metadata, schema_version) when is_map(metadata) do
    with :ok <- exact_fields(metadata, metadata_fields(schema_version)),
         :ok <- sync_pair(metadata["sync_identifier"], metadata["sync_version"]),
         :ok <- optional_nonempty_string(metadata["external_uuid"], 256),
         :ok <- optional_boolean(metadata["was_user_entered"]),
         :ok <- optional_nonempty_string(metadata["raw_time_zone"], 80),
         {:ok, supplied_time_zone} <-
           normalize_optional_metadata_timezone(metadata["time_zone"]),
         {:ok, time_zone} <-
           effective_metadata_timezone(metadata["raw_time_zone"], supplied_time_zone) do
      {:ok,
       metadata
       |> Map.put("time_zone", time_zone)
       |> compact()
       |> pseudonymize_sync_identifier()
       |> pseudonymize_external_uuid()}
    else
      _ -> {:error, "invalid_metadata"}
    end
  end

  defp metadata(_metadata, _schema_version), do: {:error, "invalid_metadata"}

  defp metadata_fields(1), do: @metadata_fields_v1
  defp metadata_fields(schema_version) when schema_version in [2, 3], do: @metadata_fields_v2

  defp effective_metadata_timezone(nil, supplied_time_zone), do: {:ok, supplied_time_zone}

  defp effective_metadata_timezone(raw_time_zone, _supplied_time_zone)
       when raw_time_zone in ["UTC", "Etc/UTC"],
       do: {:ok, "Etc/UTC"}

  defp effective_metadata_timezone(raw_time_zone, _supplied_time_zone) do
    if String.contains?(raw_time_zone, "/") do
      case timezone(raw_time_zone) do
        {:ok, timezone} -> {:ok, timezone}
        _ -> {:ok, nil}
      end
    else
      {:ok, nil}
    end
  end

  defp sample_interval(started_at, ended_at) do
    with {:ok, interval} <- interval(started_at, ended_at),
         comparison when comparison in [:lt, :eq] <-
           DateTime.compare(interval.started, interval.ended) do
      semantics = if(comparison == :eq, do: "instant", else: "interval")
      {:ok, %{interval | time_semantics: semantics}}
    else
      _ -> {:error, "invalid_interval"}
    end
  end

  defp strict_interval(started_at, ended_at) do
    with {:ok, interval} <- interval(started_at, ended_at),
         :lt <- DateTime.compare(interval.started, interval.ended) do
      {:ok, %{interval | time_semantics: "session"}}
    else
      _ -> {:error, "invalid_interval"}
    end
  end

  defp interval(started_at, ended_at) do
    with {:ok, started, started_offset, local_date} <- parse_datetime(started_at),
         {:ok, ended, ended_offset, _end_local_date} <- parse_datetime(ended_at) do
      {:ok,
       %{
         started: started,
         ended: ended,
         started_at: DateTime.to_iso8601(started),
         ended_at: DateTime.to_iso8601(ended),
         started_offset: started_offset,
         ended_offset: ended_offset,
         local_date: local_date,
         time_semantics: nil
       }}
    end
  end

  defp parse_datetime(value) when is_binary(value) and byte_size(value) <= 80 do
    with {:ok, datetime, offset} <- DateTime.from_iso8601(value),
         <<date::binary-size(10), _rest::binary>> <- value,
         {:ok, _date} <- Date.from_iso8601(date),
         {:ok, utc} <- DateTime.shift_zone(datetime, "Etc/UTC") do
      {:ok, utc, offset, date}
    else
      _ -> {:error, "invalid_datetime"}
    end
  end

  defp parse_datetime(_value), do: {:error, "invalid_datetime"}

  defp timezone_matches(timezone, interval) do
    with {:ok, _local_start} <- DateTime.shift_zone(interval.started, timezone),
         {:ok, _local_end} <- DateTime.shift_zone(interval.ended, timezone) do
      :ok
    else
      _ -> {:error, "invalid_timezone"}
    end
  end

  defp optional_timezone_matches(nil, _interval), do: :ok
  defp optional_timezone_matches(timezone, interval), do: timezone_matches(timezone, interval)

  defp localize_interval(interval, nil) do
    {:ok,
     interval
     |> Map.put(:local_date, interval.started |> DateTime.to_date() |> Date.to_iso8601())
     |> Map.put(:timezone_known, false)}
  end

  defp localize_interval(interval, timezone) do
    with {:ok, local} <- DateTime.shift_zone(interval.started, timezone) do
      {:ok,
       interval
       |> Map.put(:local_date, local |> DateTime.to_date() |> Date.to_iso8601())
       |> Map.put(:timezone_known, true)}
    else
      _ -> {:error, "invalid_timezone"}
    end
  end

  defp sleep_day(ended_at, timezone) do
    ended_at
    |> DateTime.shift_zone!(timezone)
    |> DateTime.to_date()
    |> Date.to_iso8601()
  end

  defp total(nil, _expected_unit), do: {:ok, nil}

  defp total(total, expected_unit) when is_map(total) do
    with :ok <- exact_fields(total, @total_fields),
         :ok <- finite_number(total["value"]),
         true <- total["value"] >= 0,
         true <- total["unit"] == expected_unit do
      {:ok, total["value"]}
    else
      _ -> {:error, "invalid_workout_total"}
    end
  end

  defp total(_total, _expected_unit), do: {:error, "invalid_workout_total"}

  defp canonical_total(nil, _unit), do: nil
  defp canonical_total(value, unit), do: %{"value" => value, "unit" => unit}

  defp workout_type(value, activities) do
    if Enum.all?(activities, &(&1["activity_type"] == value)),
      do: workout_type(value),
      else: {"other", 1}
  end

  defp workout_type(value) do
    case Map.fetch(@workout_types, value) do
      {:ok, type} -> {type, 0}
      :error -> {"other", 1}
    end
  end

  defp workout_statistics_source(source, _schema_version)
       when source in ["all_statistics", "statistics_for_quantity_type"],
       do: :ok

  defp workout_statistics_source("not_collected", schema_version) when schema_version in [2, 3],
    do: :ok

  defp workout_statistics_source(_source, _schema_version),
    do: {:error, "invalid_workout_statistics_source"}

  defp workout_statistics_consistency("not_collected", nil, nil), do: :ok

  defp workout_statistics_consistency("not_collected", _energy, _distance),
    do: {:error, "invalid_workout_statistics_source"}

  defp workout_statistics_consistency(_source, _energy, _distance), do: :ok

  defp producer("com.apple." <> _rest), do: "apple"
  defp producer("com.apple"), do: "apple"

  defp producer(bundle_id) do
    digest = CanonicalHash.sha256(["healthkit_source", bundle_id]) |> String.slice(0, 32)
    "healthkit.#{digest}"
  end

  defp lineage_key(bundle_id, resource_kind, type_identity, uuid, metadata) do
    case metadata do
      %{"sync_identifier_hash" => sync_identifier_hash, "sync_version" => _sync_version} ->
        CanonicalHash.sha256([
          "healthkit_sync",
          bundle_id,
          resource_kind,
          type_identity,
          sync_identifier_hash
        ])

      %{"external_uuid_hash" => external_uuid_hash} ->
        CanonicalHash.sha256([
          "healthkit_external_uuid",
          bundle_id,
          resource_kind,
          type_identity,
          external_uuid_hash
        ])

      _ ->
        CanonicalHash.sha256(["healthkit_uuid", bundle_id, resource_kind, uuid])
    end
  end

  defp provider_revision(%{"sync_version" => version}) when is_integer(version),
    do: Integer.to_string(version)

  defp provider_revision(_metadata), do: nil

  defp deleted_resource_kind("quantity", _schema_version),
    do: {:ok, "apple_health.quantity_sample"}

  defp deleted_resource_kind("workout", _schema_version), do: {:ok, "apple_health.workout"}

  defp deleted_resource_kind("sleep_sample", schema_version) when schema_version in [2, 3],
    do: {:ok, "apple_health.sleep_sample"}

  defp deleted_resource_kind("sleep_session", _schema_version),
    do: {:ok, "apple_health.sleep_session"}

  defp deleted_resource_kind(_kind, _schema_version), do: {:error, "invalid_tombstone"}

  defp matching_sleep_timezone(nil, _timezone), do: :ok
  defp matching_sleep_timezone(timezone, timezone), do: :ok
  defp matching_sleep_timezone(_metadata_timezone, _timezone), do: {:error, "timezone_mismatch"}

  defp sleep_anchor_value("HKCategoryValueSleepAnalysisInBed"), do: :ok
  defp sleep_anchor_value(_value), do: {:error, "invalid_sleep_anchor"}

  defp sync_pair(nil, nil), do: :ok

  defp sync_pair(identifier, version)
       when is_binary(identifier) and byte_size(identifier) > 0 and byte_size(identifier) <= 256 and
              is_integer(version) and version >= 0 and version <= @max_sync_version,
       do: :ok

  defp sync_pair(_identifier, _version), do: {:error, "invalid_sync_metadata"}

  defp normalize_optional_metadata_timezone(nil), do: {:ok, nil}

  defp normalize_optional_metadata_timezone(value)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= 80 do
    case timezone(value) do
      {:ok, timezone} -> {:ok, timezone}
      _ -> {:error, "invalid_timezone"}
    end
  end

  defp normalize_optional_metadata_timezone(_value), do: {:error, "invalid_timezone"}

  defp timezone(value) when is_binary(value) and byte_size(value) <= 80 do
    case DateTime.shift_zone(~U[2000-01-01 00:00:00Z], value) do
      {:ok, _datetime} -> {:ok, value}
      _ -> {:error, "invalid_timezone"}
    end
  end

  defp timezone(_value), do: {:error, "invalid_timezone"}

  defp validate_observations(observations) do
    Enum.reduce_while(observations, :ok, fn observation, :ok ->
      case MetricCatalog.validate_observation(observation) do
        {:ok, _observation} -> {:cont, :ok}
        _ -> {:halt, {:error, "invalid_observation"}}
      end
    end)
  end

  defp duration_minutes(started_at, ended_at) do
    {:ok, started, _offset} = DateTime.from_iso8601(started_at)
    {:ok, ended, _offset} = DateTime.from_iso8601(ended_at)
    DateTime.diff(ended, started, :microsecond) / 60_000_000
  end

  defp exact_fields(map, allowed) when is_map(map) do
    if Enum.all?(Map.keys(map), &(&1 in allowed)), do: :ok, else: {:error, "unknown_field"}
  end

  defp exact_fields(_map, _allowed), do: {:error, "invalid_object"}

  defp uuid(value) when is_binary(value) do
    normalized = String.downcase(value)
    if Regex.match?(@uuid, normalized), do: {:ok, normalized}, else: {:error, "invalid_uuid"}
  end

  defp uuid(_value), do: {:error, "invalid_uuid"}

  defp bundle_id(value) when is_binary(value) and byte_size(value) <= 200 do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/, value),
      do: :ok,
      else: {:error, "invalid_bundle_id"}
  end

  defp bundle_id(_value), do: {:error, "invalid_bundle_id"}

  defp identifier(value, max) when is_binary(value) and byte_size(value) <= max do
    if Regex.match?(@identifier, value), do: :ok, else: {:error, "invalid_identifier"}
  end

  defp identifier(_value, _max), do: {:error, "invalid_identifier"}

  defp bounded_string(value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max,
       do: :ok

  defp bounded_string(_value, _max), do: {:error, "invalid_string"}

  defp optional_string(nil, _max), do: :ok

  defp optional_string(value, max) when is_binary(value) and byte_size(value) <= max,
    do: :ok

  defp optional_string(_value, _max), do: {:error, "invalid_string"}

  defp optional_nonempty_string(nil, _max), do: :ok
  defp optional_nonempty_string(value, max), do: bounded_string(value, max)

  defp optional_boolean(nil), do: :ok
  defp optional_boolean(value) when is_boolean(value), do: :ok
  defp optional_boolean(_value), do: {:error, "invalid_boolean"}

  defp finite_number(value)
       when is_integer(value) and abs(value) <= @max_abs_numeric,
       do: :ok

  defp finite_number(value)
       when is_float(value) and value == value and abs(value) <= @max_abs_numeric,
       do: :ok

  defp finite_number(_value), do: {:error, "invalid_number"}

  defp positive_count(value, schema_version)
       when is_integer(value) and value > 0 and schema_version in [1, 2] and
              value <= @max_legacy_quantity_count,
       do: :ok

  defp positive_count(value, 3)
       when is_integer(value) and value > 0 and value <= @max_quantity_count,
       do: :ok

  defp positive_count(_value, _schema_version), do: {:error, "invalid_quantity_count"}

  defp base_revision(value)
       when is_integer(value) and value >= 0 and value <= @max_base_revision,
       do: :ok

  defp base_revision(_value), do: {:error, "invalid_base_revision"}

  defp unique_values?(items, key) do
    values = Enum.map(items, & &1[key])
    length(values) == MapSet.size(MapSet.new(values))
  end

  defp unique_object_identities?(objects) do
    identities = Enum.map(objects, &{&1["resource_kind"], &1["external_id"]})
    length(identities) == MapSet.size(MapSet.new(identities))
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp pseudonymize_external_uuid(%{"external_uuid" => external_uuid} = metadata) do
    metadata
    |> Map.delete("external_uuid")
    |> Map.put(
      "external_uuid_hash",
      CanonicalHash.sha256(["healthkit_external_uuid", external_uuid])
    )
  end

  defp pseudonymize_external_uuid(metadata), do: metadata

  defp pseudonymize_sync_identifier(%{"sync_identifier" => sync_identifier} = metadata) do
    metadata
    |> Map.delete("sync_identifier")
    |> Map.put(
      "sync_identifier_hash",
      CanonicalHash.sha256(["healthkit_sync_identifier", sync_identifier])
    )
  end

  defp pseudonymize_sync_identifier(metadata), do: metadata

  defp map_ok(items, mapper) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case mapper.(item) do
        {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end
end
