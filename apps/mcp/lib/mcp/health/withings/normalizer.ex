defmodule Mcp.Health.Withings.Normalizer do
  @moduledoc false

  alias Mcp.Health.{CanonicalHash, Ingest}

  @mapping_version 1

  @weight 1
  @height 4
  @fat_free_mass 5
  @fat_ratio 6
  @fat_mass 8
  @diastolic 9
  @systolic 10
  @heart_pulse 11
  @temperature 12
  @spo2 54
  @body_temperature 71
  @skin_temperature 73
  @muscle_mass 76
  @hydration 77
  @bone_mass 88

  @body_types [
    @weight,
    @fat_free_mass,
    @fat_ratio,
    @fat_mass,
    @muscle_mass,
    @hydration,
    @bone_mass
  ]

  @known_types @body_types ++
                 [
                   @height,
                   @diastolic,
                   @systolic,
                   @heart_pulse,
                   @temperature,
                   @spo2,
                   @body_temperature,
                   @skin_temperature
                 ]

  @apple_model_ids [1051, 1052, 1057, 1058, 1059]
  @google_model_ids [1053, 1054]
  @sleep_unmapped_fields ~w(
    durationtosleep wakeupcount out_of_bed_count deepsleepduration
    lightsleepduration remsleepduration
  )

  def mapping_version, do: @mapping_version

  def ingest_measure_group(group, fallback_timezone, opts \\ []) do
    with {:ok, object} <- measure_group_object(group, fallback_timezone) do
      ingest_objects([object], opts)
    end
  end

  def ingest_sleep_summary(summary, fallback_timezone, opts \\ []) do
    with {:ok, object} <- sleep_summary_object(summary, fallback_timezone) do
      ingest_objects([object], opts)
    end
  end

  def ingest_legacy_measure_group(group, local_date, fallback_timezone, opts \\ []) do
    with {:ok, object} <- measure_group_object(group, fallback_timezone),
         {:ok, object} <- force_local_date(object, local_date) do
      ingest_objects([object],
        transport_kind: "legacy",
        projection_mode: "historical_backfill",
        connection_id: opts[:connection_id]
      )
    end
  end

  def ingest_legacy_sleep(row, fallback_timezone, opts \\ []) do
    with {:ok, raw} <- decode_raw(row["raw_payload"]),
         {:ok, external_id} <- external_id(raw["id"]),
         true <- row["source_event_id"] == "withings-sleep-#{external_id}",
         {:ok, object} <- sleep_summary_object(raw, fallback_timezone),
         {:ok, object} <- force_local_date(object, row["local_date"]) do
      ingest_objects([object],
        transport_kind: "legacy",
        projection_mode: "historical_backfill",
        connection_id: opts[:connection_id]
      )
    else
      _ -> {:error, "invalid_legacy_sleep"}
    end
  end

  def tombstone_measure_group(external_id, provider_revision, opts \\ []) do
    ingest_tombstone("withings.measure_group", external_id, provider_revision, opts)
  end

  def tombstone_sleep_summary(external_id, provider_revision, opts \\ []) do
    ingest_tombstone("withings.sleep_summary", external_id, provider_revision, opts)
  end

  def measure_group_object(group, fallback_timezone)
      when is_map(group) and is_binary(fallback_timezone) do
    with {:ok, external_id} <- external_id(group["grpid"]),
         {:ok, measured_at} <- unix_datetime(group["date"]),
         {:ok, measures, by_type} <- measures(group["measures"]),
         {:ok, timezone} <- timezone(group["timezone"], fallback_timezone),
         {:ok, local_date} <- local_date(measured_at, timezone) do
      group = Map.put(group, "measures", measures)
      completeness = measure_completeness(group["attrib"])
      method = if(group["attrib"] in [2, 4], do: "manual", else: "device_sample")
      producer = producer(group)

      observations =
        []
        |> add_measure(by_type, @weight, "weight", "body.weight", "kg", method, completeness)
        |> add_measure(
          by_type,
          @fat_free_mass,
          "fat_free_mass",
          "body.fat_free_mass",
          "kg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @fat_ratio,
          "body_fat",
          "body.body_fat",
          "percent",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @fat_mass,
          "fat_mass",
          "body.fat_mass",
          "kg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @muscle_mass,
          "muscle_mass",
          "body.muscle_mass",
          "kg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @hydration,
          "hydration",
          "body.hydration",
          "kg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @bone_mass,
          "bone_mass",
          "body.bone_mass",
          "kg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @diastolic,
          "blood_pressure_diastolic",
          "blood_pressure.diastolic",
          "mmHg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @systolic,
          "blood_pressure_systolic",
          "blood_pressure.systolic",
          "mmHg",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @heart_pulse,
          "heart_rate",
          "heart_rate.sample",
          "bpm",
          method,
          completeness
        )
        |> add_preferred_temperature(by_type, method, completeness)
        |> add_measure(
          by_type,
          @skin_temperature,
          "skin_temperature",
          "skin.temperature",
          "degC",
          method,
          completeness
        )
        |> add_measure(
          by_type,
          @spo2,
          "oxygen_saturation",
          "oxygen_saturation",
          "percent",
          method,
          completeness
        )
        |> Enum.map(&Map.merge(&1, %{"started_at" => measured_at, "local_date" => local_date}))

      {:ok,
       %{
         "resource_kind" => "withings.measure_group",
         "external_id" => external_id,
         "provider_revision" => provider_revision(group["modified"]),
         "mapping_version" => @mapping_version,
         "producer" => producer,
         "device_id" => device_id(group, producer),
         "device_model" => device_model(group),
         "lineage_key" => lineage_key(producer, "withings.measure_group", external_id),
         "started_at" => measured_at,
         "ended_at" => nil,
         "local_date" => local_date,
         "time_semantics" => "instant",
         "timezone" => timezone,
         "payload" => group,
         "observations" => observations,
         "sessions" => [],
         "assessments" => [],
         "unmapped_count" => max(length(measures) - length(observations), 0)
       }}
    end
  end

  def measure_group_object(_, _), do: {:error, "invalid_measure_group"}

  def sleep_summary_object(summary, fallback_timezone)
      when is_map(summary) and is_binary(fallback_timezone) do
    with {:ok, external_id} <- external_id(summary["id"]),
         {:ok, local_date} <- date(summary["date"]),
         {:ok, timezone} <- timezone(summary["timezone"], fallback_timezone),
         {:ok, {started_at, ended_at}} <-
           optional_unix_interval(summary["startdate"], summary["enddate"]) do
      data = if(is_map(summary["data"]), do: summary["data"], else: %{})

      completeness =
        case summary["completed"] do
          true -> "complete"
          false -> "partial"
          _ -> "unknown"
        end

      observations =
        []
        |> add_observation(
          "sleep_duration",
          "sleep.duration",
          seconds_to_minutes(data["total_sleep_time"] || data["asleepduration"]),
          "min",
          "provider_summary",
          completeness
        )
        |> add_observation(
          "in_bed_duration",
          "sleep.in_bed_duration",
          seconds_to_minutes(data["total_timeinbed"]),
          "min",
          "provider_summary",
          completeness
        )
        |> add_observation(
          "sleep_efficiency",
          "sleep.efficiency",
          efficiency_ratio(data["sleep_efficiency"]),
          "ratio",
          "provider_summary",
          completeness
        )
        |> add_observation(
          "average_heart_rate",
          "heart_rate.average",
          numeric(data["hr_average"]),
          "bpm",
          "provider_summary",
          completeness
        )
        |> Enum.map(
          &Map.merge(&1, %{
            "started_at" => started_at,
            "ended_at" => ended_at,
            "local_date" => local_date,
            "time_semantics" => "sleep_day"
          })
        )

      score = numeric(data["sleep_score"])

      assessments =
        if is_number(score) do
          [
            %{
              "key" => "sleep_score",
              "assessment_id" => "withings.sleep_score",
              "state" => "available",
              "value" => score,
              "unit" => "score",
              "period_start" => started_at,
              "period_end" => ended_at,
              "local_date" => local_date,
              "time_semantics" => "sleep_day",
              "completeness" => completeness
            }
          ]
        else
          []
        end

      sessions =
        if valid_interval?(started_at, ended_at) do
          [
            %{
              "key" => "sleep",
              "session_kind" => "sleep",
              "canonical_type" => "sleep",
              "provider_type" => sleep_provider_type(summary),
              "started_at" => started_at,
              "ended_at" => ended_at,
              "local_date" => local_date,
              "time_semantics" => "sleep_day",
              "completeness" => completeness,
              "segments" => []
            }
          ]
        else
          []
        end

      unmapped_count = Enum.count(@sleep_unmapped_fields, &is_number(data[&1]))

      {:ok,
       %{
         "resource_kind" => "withings.sleep_summary",
         "external_id" => external_id,
         "provider_revision" => provider_revision(summary["modified"]),
         "mapping_version" => @mapping_version,
         "producer" => "withings",
         "device_id" => string_value(summary["hash_deviceid"]),
         "device_model" => device_model(summary),
         "lineage_key" => lineage_key("withings", "withings.sleep_summary", external_id),
         "started_at" => started_at,
         "ended_at" => ended_at,
         "local_date" => local_date,
         "time_semantics" => "sleep_day",
         "timezone" => timezone,
         "payload" => summary,
         "observations" => observations,
         "sessions" => sessions,
         "assessments" => assessments,
         "unmapped_count" => unmapped_count
       }}
    end
  end

  def sleep_summary_object(_, _), do: {:error, "invalid_sleep_summary"}

  def legacy_counts(group) when is_map(group) do
    measures = List.wrap(group["measures"])
    types = Enum.map(measures, & &1["type"])
    has_bp = Enum.any?([@systolic, @diastolic], &(&1 in types))
    body = if Enum.any?(@body_types, &(&1 in types)), do: 1, else: 0

    singles =
      0
      |> increment_if(@body_temperature in types)
      |> increment_if(@skin_temperature in types)
      |> increment_if(@temperature in types and @body_temperature not in types)
      |> increment_if(@spo2 in types)
      |> increment_if(@heart_pulse in types and not has_bp)

    unknown = Enum.count(types, &(&1 not in @known_types))

    %{
      body_composition_upserted: body,
      vitals_upserted: if(has_bp, do: 1, else: 0) + singles + unknown,
      unknown_meastypes_bucketed: unknown
    }
  end

  def legacy_counts(_),
    do: %{body_composition_upserted: 0, vitals_upserted: 0, unknown_meastypes_bucketed: 0}

  defp ingest_tombstone(resource_kind, external_id, provider_revision, opts) do
    with {:ok, external_id} <- external_id(external_id) do
      ingest_objects(
        [
          %{
            "resource_kind" => resource_kind,
            "external_id" => external_id,
            "provider_revision" => provider_revision(provider_revision),
            "mapping_version" => @mapping_version,
            "operation" => "delete"
          }
        ],
        opts
      )
    end
  end

  defp ingest_objects(objects, opts) do
    connection_id = opts[:connection_id]
    transport_kind = Keyword.get(opts, :transport_kind, "cloud_pull")

    if is_binary(connection_id) and connection_id != "" do
      command = %{
        "source" => %{
          "connector" => "withings",
          "connection_id" => connection_id,
          "transport_kind" => transport_kind
        },
        "idempotency_key" => idempotency_key(objects),
        "schema_version" => 1,
        "objects" => objects
      }

      Ingest.ingest_provider_batch(command,
        projection_mode: Keyword.get(opts, :projection_mode, "live"),
        provider_revision_policy:
          if(transport_kind == "legacy", do: :unordered, else: :monotonic_integer)
      )
    else
      {:error, "missing_source_identity"}
    end
  end

  defp measures(value) when is_list(value) do
    with true <- Enum.all?(value, &valid_measure?/1),
         types = Enum.map(value, & &1["type"]),
         true <- length(types) == MapSet.size(MapSet.new(types)) do
      sorted = Enum.sort_by(value, & &1["type"])
      {:ok, sorted, Map.new(sorted, &{&1["type"], decode(&1)})}
    else
      _ -> {:error, "invalid_or_duplicate_measure"}
    end
  end

  defp measures(_), do: {:error, "invalid_or_duplicate_measure"}

  defp valid_measure?(%{"type" => type, "value" => value, "unit" => unit}),
    do: is_integer(type) and is_number(value) and is_integer(unit)

  defp valid_measure?(_), do: false

  defp decode(%{"value" => value, "unit" => unit}), do: value * :math.pow(10, unit)

  defp add_preferred_temperature(observations, by_type, method, completeness) do
    type = if(Map.has_key?(by_type, @body_temperature), do: @body_temperature, else: @temperature)

    add_measure(
      observations,
      by_type,
      type,
      "body_temperature",
      "body.temperature",
      "degC",
      method,
      completeness
    )
  end

  defp add_measure(observations, by_type, type, key, metric, unit, method, completeness) do
    add_observation(
      observations,
      key,
      metric,
      Map.get(by_type, type),
      unit,
      method,
      completeness
    )
  end

  defp add_observation(observations, _key, _metric, nil, _unit, _method, _completeness),
    do: observations

  defp add_observation(observations, key, metric, value, unit, method, completeness) do
    observations ++
      [
        %{
          "key" => key,
          "metric_id" => metric,
          "value" => value,
          "unit" => unit,
          "method" => method,
          "completeness" => completeness
        }
      ]
  end

  defp producer(%{"attrib" => attrib}) when attrib in [2, 4], do: "manual"

  defp producer(group) do
    case provider_model_id(group) do
      model_id when model_id in @apple_model_ids -> "apple_health"
      model_id when model_id in @google_model_ids -> "google_health"
      1055 -> "google_fit"
      1056 -> "samsung_health"
      1060 -> "google_health_connect"
      1061 -> "iglucose"
      1062 -> "huawei_health"
      1063 -> "lingo"
      _ -> "withings"
    end
  end

  defp measure_completeness(attrib) when attrib in [0, 2, 5, 7, 8, 15], do: "complete"
  defp measure_completeness(attrib) when attrib in [1, 4], do: "partial"
  defp measure_completeness(_attrib), do: "unknown"

  defp device_id(_group, "manual"), do: ""

  defp device_id(group, _producer),
    do: string_value(group["hash_deviceid"]) || ""

  defp device_model(%{"model" => model}) when is_binary(model) and model != "", do: model

  defp device_model(group) do
    case provider_model_id(group) do
      model_id when is_integer(model_id) -> "model_id:#{model_id}"
      _ -> if(is_integer(group["model"]), do: "model:#{group["model"]}")
    end
  end

  # The provider API names this field `modelid`. Retain `model_id` only as a
  # compatibility fallback for already captured synthetic or legacy payloads.
  defp provider_model_id(%{"modelid" => model_id}) when is_integer(model_id), do: model_id
  defp provider_model_id(%{"model_id" => model_id}) when is_integer(model_id), do: model_id
  defp provider_model_id(_), do: nil

  defp sleep_provider_type(%{"model" => 16}), do: "tracker"
  defp sleep_provider_type(%{"model" => 32}), do: "sleep_monitor"
  defp sleep_provider_type(_), do: "sleep_summary"

  defp lineage_key(producer, resource_kind, external_id)
       when producer in ["withings", "manual"] do
    CanonicalHash.sha256([producer, resource_kind, external_id])
  end

  defp lineage_key(_producer, _resource_kind, _external_id), do: nil

  defp provider_revision(nil), do: nil

  defp provider_revision(value) when is_binary(value) or is_integer(value),
    do: value |> to_string() |> String.slice(0, 256)

  defp provider_revision(_), do: nil

  defp idempotency_key(objects) do
    digest = objects |> Enum.map(&Map.delete(&1, "revision")) |> CanonicalHash.sha256()
    "withings:#{digest}"
  end

  defp unix_datetime(value) when is_integer(value) do
    case DateTime.from_unix(value, :second) do
      {:ok, datetime} -> {:ok, DateTime.to_iso8601(datetime)}
      _ -> {:error, "invalid_datetime"}
    end
  end

  defp unix_datetime(_), do: {:error, "invalid_datetime"}

  defp optional_unix_interval(nil, nil), do: {:ok, {nil, nil}}

  defp optional_unix_interval(start_value, end_value) do
    with {:ok, started_at} <- unix_datetime(start_value),
         {:ok, ended_at} <- unix_datetime(end_value),
         true <- valid_interval?(started_at, ended_at) do
      {:ok, {started_at, ended_at}}
    else
      _ -> {:error, "invalid_sleep_interval"}
    end
  end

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

  defp timezone(value, fallback) do
    timezone = if(is_binary(value) and value != "", do: value, else: fallback)

    case DateTime.shift_zone(DateTime.utc_now(), timezone) do
      {:ok, _datetime} -> {:ok, timezone}
      _ -> {:error, "invalid_timezone"}
    end
  end

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, _date} -> {:ok, value}
      _ -> {:error, "invalid_local_date"}
    end
  end

  defp date(_), do: {:error, "invalid_local_date"}

  defp external_id(value) when is_binary(value) and value != "", do: {:ok, value}
  defp external_id(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp external_id(_), do: {:error, "missing_external_id"}

  defp seconds_to_minutes(value) when is_number(value), do: value / 60
  defp seconds_to_minutes(_), do: nil

  defp efficiency_ratio(value) when is_number(value) and value >= 0 and value <= 1,
    do: value * 1.0

  defp efficiency_ratio(value) when is_number(value) and value > 1 and value <= 100,
    do: value / 100

  defp efficiency_ratio(_), do: nil

  defp numeric(value) when is_integer(value) or is_float(value), do: value
  defp numeric(_), do: nil

  defp string_value(value) when is_binary(value) and value != "", do: value
  defp string_value(_), do: nil

  defp force_local_date(object, local_date) do
    with {:ok, local_date} <- date(local_date) do
      {:ok,
       object
       |> Map.put("local_date", local_date)
       |> Map.update!(
         "observations",
         &Enum.map(&1, fn row -> Map.put(row, "local_date", local_date) end)
       )
       |> Map.update!(
         "sessions",
         &Enum.map(&1, fn row -> Map.put(row, "local_date", local_date) end)
       )
       |> Map.update!(
         "assessments",
         &Enum.map(&1, fn row -> Map.put(row, "local_date", local_date) end)
       )}
    end
  end

  defp decode_raw(value) when is_map(value), do: {:ok, value}

  defp decode_raw(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, "invalid_raw_payload"}
    end
  end

  defp decode_raw(_), do: {:error, "invalid_raw_payload"}

  defp increment_if(value, true), do: value + 1
  defp increment_if(value, false), do: value
end
