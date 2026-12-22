defmodule Mcp.Health.MetricCatalog do
  @moduledoc """
  Closed semantic catalog for provider-neutral Health observations.

  Provider payloads may retain fields that are not mapped yet, but only entries
  declared here can become observations, daily projections, or provider
  assessments. Units, methods, aggregation, and time semantics are therefore
  code-owned rather than data-created.
  """

  @completeness ~w(complete partial unknown stale)
  @time_semantics ~w(instant interval calendar_day sleep_day session physiological_cycle)
  @absolute_numeric_limit 1_000_000_000_000

  def metrics do
    %{
      "activity.active_energy" =>
        metric(
          "kcal",
          %{
            "provider_summary" => "latest",
            "workout_sum" => "sum"
          },
          ~w(calendar_day session physiological_cycle),
          min: 0
        ),
      "activity.distance" =>
        metric(
          "m",
          %{"provider_summary" => "latest", "workout_sum" => "sum"},
          ~w(calendar_day session),
          min: 0
        ),
      "activity.steps" =>
        metric(
          "count",
          %{"provider_summary" => "latest", "sample_sum" => "sum"},
          ~w(calendar_day session),
          min: 0
        ),
      "blood_glucose" =>
        metric(
          "mg/dL",
          %{"device_sample" => "average", "manual" => "latest"},
          ~w(instant interval calendar_day),
          min: 0
        ),
      "blood_pressure.diastolic" =>
        metric(
          "mmHg",
          %{"device_sample" => "latest", "manual" => "latest"},
          ~w(instant calendar_day),
          min: 0
        ),
      "blood_pressure.systolic" =>
        metric(
          "mmHg",
          %{"device_sample" => "latest", "manual" => "latest"},
          ~w(instant calendar_day),
          min: 0
        ),
      "body.body_fat" =>
        metric(
          "percent",
          %{"device_sample" => "latest", "manual" => "latest"},
          ~w(instant calendar_day),
          min: 0,
          max: 100
        ),
      "energy.total" =>
        metric(
          "kcal",
          %{"provider_summary" => "latest"},
          ~w(calendar_day session physiological_cycle),
          min: 0
        ),
      "body.bone_mass" => mass_metric(),
      "body.fat_free_mass" => mass_metric(),
      "body.fat_mass" => mass_metric(),
      "body.hydration" => mass_metric(),
      "body.muscle_mass" => mass_metric(),
      "body.temperature" =>
        metric(
          "degC",
          %{"device_sample" => "latest", "manual" => "latest"},
          ~w(instant calendar_day)
        ),
      "body.weight" => mass_metric(),
      "heart_rate.resting" =>
        metric(
          "bpm",
          %{"provider_summary" => "latest", "resting_estimate" => "latest"},
          ~w(calendar_day sleep_day physiological_cycle),
          min: 0
        ),
      "heart_rate.average" =>
        metric(
          "bpm",
          %{"provider_summary" => "latest"},
          ~w(calendar_day sleep_day session physiological_cycle),
          min: 0
        ),
      "heart_rate.maximum" =>
        metric(
          "bpm",
          %{"provider_summary" => "latest"},
          ~w(calendar_day sleep_day session physiological_cycle),
          min: 0
        ),
      "heart_rate.sample" =>
        metric(
          "bpm",
          %{"device_sample" => "average", "manual" => "latest"},
          ~w(instant interval calendar_day session),
          min: 0
        ),
      "hrv.rmssd" =>
        metric(
          "ms",
          %{"rmssd" => "latest"},
          ~w(instant calendar_day sleep_day session physiological_cycle),
          min: 0
        ),
      "hrv.sdnn" =>
        metric(
          "ms",
          %{"sdnn" => "latest"},
          ~w(instant calendar_day sleep_day session physiological_cycle),
          min: 0
        ),
      "oxygen_saturation" =>
        metric(
          "percent",
          %{"device_sample" => "average", "provider_summary" => "latest"},
          ~w(instant interval calendar_day sleep_day session),
          min: 0,
          max: 100
        ),
      "respiratory_rate" =>
        metric(
          "breaths/min",
          %{"device_sample" => "average", "provider_summary" => "latest"},
          ~w(instant interval calendar_day sleep_day session),
          min: 0
        ),
      "skin.temperature" =>
        metric(
          "degC",
          %{"device_sample" => "average", "provider_summary" => "latest"},
          ~w(instant interval calendar_day sleep_day session)
        ),
      "sleep.duration" =>
        metric(
          "min",
          %{"provider_summary" => "latest", "session_derived" => "sum"},
          ~w(sleep_day session physiological_cycle),
          min: 0
        ),
      "sleep.efficiency" =>
        metric(
          "ratio",
          %{"provider_summary" => "latest", "session_derived" => "average"},
          ~w(sleep_day session physiological_cycle),
          min: 0,
          max: 1
        ),
      "sleep.in_bed_duration" =>
        metric(
          "min",
          %{"provider_summary" => "latest", "session_derived" => "sum"},
          ~w(sleep_day session physiological_cycle),
          min: 0
        ),
      "vo2_max" =>
        metric(
          "mL/kg/min",
          %{"provider_estimate" => "latest"},
          ~w(calendar_day session physiological_cycle),
          min: 0
        )
    }
  end

  def assessments do
    %{
      "garmin.body_battery" => assessment("garmin", "score", 0, 100),
      "garmin.stress" => assessment("garmin", "score", 0, 100),
      "garmin.training_readiness" => assessment("garmin", "score", 0, 100),
      "oura.readiness_score" => assessment("oura", "score", 0, 100),
      "oura.sleep_score" => assessment("oura", "score", 0, 100),
      "whoop.recovery_score" => assessment("whoop", "score", 0, 100),
      "whoop.sleep_consistency" => assessment("whoop", "score", 0, 100),
      "whoop.sleep_performance" => assessment("whoop", "score", 0, 100),
      "whoop.strain" => assessment("whoop", "score", 0, 21),
      "whoop.workout_strain" => assessment("whoop", "score", 0, 21),
      "withings.sleep_score" => assessment("withings", "score", 0, 100)
    }
  end

  @workout_types ~w(
    strength cardio_steady cardio_intense hiit mobility walking running cycling
    swimming rowing hiking elliptical yoga other
  )
  @sleep_stages ~w(in_bed awake asleep_unspecified core deep rem unmapped)
  @workout_segments ~w(warmup work recovery cooldown other unmapped)

  def completeness_states, do: @completeness
  def time_semantics, do: @time_semantics

  def fetch_metric(id), do: Map.fetch(metrics(), id)
  def fetch_assessment(id), do: Map.fetch(assessments(), id)

  def aggregation(metric_id, method) do
    with {:ok, spec} <- fetch_metric(metric_id),
         {:ok, aggregation} <- Map.fetch(spec.methods, method) do
      {:ok, aggregation}
    else
      :error -> {:error, :unknown_metric_or_method}
    end
  end

  def validate_observation(observation) when is_map(observation) do
    with :ok <- required_string(observation, "key", 256),
         {:ok, spec} <- known_metric(observation["metric_id"]),
         :ok <- numeric(observation["value"]),
         :ok <- exact(observation["unit"], spec.unit, :invalid_unit),
         :ok <- member(observation["method"], Map.keys(spec.methods), :invalid_method),
         :ok <-
           member(observation["time_semantics"], spec.time_semantics, :invalid_time_semantics),
         :ok <- member(observation["completeness"], @completeness, :invalid_completeness),
         :ok <- date(observation["local_date"]),
         :ok <- observation_interval(observation),
         :ok <- range(observation["value"], spec) do
      {:ok, observation}
    end
  end

  def validate_observation(_), do: {:error, :invalid_observation}

  def validate_assessment(assessment) when is_map(assessment) do
    with :ok <- required_string(assessment, "key", 256),
         {:ok, spec} <- known_assessment(assessment["assessment_id"]),
         :ok <- member(assessment["state"], spec.states, :invalid_assessment_state),
         :ok <- assessment_value(assessment["state"], assessment["value"], spec),
         :ok <- exact(assessment["unit"], spec.unit, :invalid_unit),
         :ok <- member(assessment["time_semantics"], spec.time_semantics, :invalid_time_semantics),
         :ok <- member(assessment["completeness"], @completeness, :invalid_completeness),
         :ok <- date(assessment["local_date"]),
         :ok <- optional_interval(assessment["period_start"], assessment["period_end"]) do
      {:ok, assessment}
    end
  end

  def validate_assessment(_), do: {:error, :invalid_assessment}

  def validate_assessment(assessment, producer) do
    with {:ok, validated} <- validate_assessment(assessment),
         {:ok, spec} <- known_assessment(validated["assessment_id"]),
         :ok <- exact(producer, spec.producer, :invalid_assessment_producer) do
      {:ok, validated}
    end
  end

  def validate_session(session) when is_map(session) do
    with :ok <- required_string(session, "key", 256),
         :ok <- member(session["session_kind"], ~w(sleep workout), :invalid_session_kind),
         :ok <- session_type(session["session_kind"], session["canonical_type"]),
         :ok <- required_string(session, "started_at", 80),
         :ok <- required_string(session, "ended_at", 80),
         :ok <- interval(session["started_at"], session["ended_at"]),
         :ok <- optional_bounded_string(session["provider_type"], 256),
         :ok <- date(session["local_date"]),
         :ok <- session_semantics(session["session_kind"], session["time_semantics"]),
         :ok <- member(session["completeness"], @completeness, :invalid_completeness),
         :ok <- unique_keys(session["segments"] || []),
         :ok <- validate_segments(session) do
      {:ok, session}
    end
  end

  def validate_session(_), do: {:error, :invalid_session}

  def validate_session(session, timezone) do
    with {:ok, validated} <- validate_session(session),
         :ok <- validate_sleep_day(validated, timezone) do
      {:ok, validated}
    end
  end

  defp metric(unit, methods, time_semantics, opts \\ []) do
    %{
      value_kind: "number",
      unit: unit,
      methods: methods,
      time_semantics: time_semantics,
      min: opts[:min],
      max: opts[:max]
    }
  end

  defp mass_metric do
    metric("kg", %{"device_sample" => "latest", "manual" => "latest"}, ~w(instant calendar_day),
      min: 0
    )
  end

  defp assessment(producer, unit, min, max) do
    %{
      producer: producer,
      value_kind: "number",
      unit: unit,
      min: min,
      max: max,
      states: ~w(available pending unscorable calibrating unknown),
      time_semantics: ~w(calendar_day sleep_day session physiological_cycle)
    }
  end

  defp known_metric(id) do
    case fetch_metric(id) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, :unknown_metric}
    end
  end

  defp known_assessment(id) do
    case fetch_assessment(id) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, :unknown_assessment}
    end
  end

  defp numeric(value) when is_integer(value), do: :ok
  defp numeric(value) when is_float(value) and value == value, do: :ok
  defp numeric(_), do: {:error, :invalid_numeric_value}

  defp exact(value, value, _code), do: :ok
  defp exact(_, _, code), do: {:error, code}

  defp member(value, allowed, code) do
    if value in allowed, do: :ok, else: {:error, code}
  end

  defp range(value, %{min: min, max: max}) do
    cond do
      abs(value) > @absolute_numeric_limit -> {:error, :value_out_of_range}
      not is_nil(min) and value < min -> {:error, :value_out_of_range}
      not is_nil(max) and value > max -> {:error, :value_out_of_range}
      true -> :ok
    end
  end

  defp assessment_value(state, value, spec) when state in ~w(available calibrating) do
    with :ok <- numeric(value), do: range(value, spec)
  end

  defp assessment_value(state, nil, _spec)
       when state in ~w(pending unscorable unknown),
       do: :ok

  defp assessment_value(_, _, _), do: {:error, :invalid_assessment_value}

  defp required_string(map, key, max) do
    case map[key] do
      value when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max -> :ok
      _ -> {:error, :invalid_required_field}
    end
  end

  defp optional_bounded_string(nil, _max), do: :ok

  defp optional_bounded_string(value, max)
       when is_binary(value) and byte_size(value) <= max,
       do: :ok

  defp optional_bounded_string(_, _), do: {:error, :invalid_string}

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, _date} -> :ok
      _ -> {:error, :invalid_local_date}
    end
  end

  defp date(_), do: {:error, :invalid_local_date}

  defp optional_interval(nil, nil), do: :ok
  defp optional_interval(started_at, ended_at), do: interval(started_at, ended_at)

  defp observation_interval(
         %{"time_semantics" => "instant", "started_at" => started_at} = observation
       )
       when is_binary(started_at) do
    case observation["ended_at"] do
      nil -> valid_datetime(started_at)
      ended_at -> point_interval(started_at, ended_at)
    end
  end

  defp observation_interval(%{"time_semantics" => "instant"}),
    do: {:error, :invalid_instant}

  defp observation_interval(%{"time_semantics" => "interval"} = observation),
    do: interval(observation["started_at"], observation["ended_at"])

  defp observation_interval(observation),
    do: optional_interval(observation["started_at"], observation["ended_at"])

  defp valid_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> :ok
      _ -> {:error, :invalid_datetime}
    end
  end

  defp point_interval(started_at, ended_at) do
    with {:ok, started, _} <- DateTime.from_iso8601(started_at),
         {:ok, ended, _} <- DateTime.from_iso8601(ended_at),
         :eq <- DateTime.compare(started, ended) do
      :ok
    else
      _ -> {:error, :invalid_instant}
    end
  end

  defp interval(started_at, ended_at) when is_binary(started_at) and is_binary(ended_at) do
    with {:ok, started, _} <- DateTime.from_iso8601(started_at),
         {:ok, ended, _} <- DateTime.from_iso8601(ended_at),
         :lt <- DateTime.compare(started, ended) do
      :ok
    else
      _ -> {:error, :invalid_interval}
    end
  end

  defp interval(_, _), do: {:error, :invalid_interval}

  defp session_type("sleep", "sleep"), do: :ok
  defp session_type("workout", type) when type in @workout_types, do: :ok
  defp session_type(_, _), do: {:error, :invalid_session_type}

  defp session_semantics("sleep", semantics)
       when semantics in ~w(sleep_day session physiological_cycle),
       do: :ok

  defp session_semantics("workout", semantics) when semantics in ~w(calendar_day session),
    do: :ok

  defp session_semantics(_, _), do: {:error, :invalid_time_semantics}

  defp validate_sleep_day(
         %{"session_kind" => "sleep", "time_semantics" => "sleep_day"} = session,
         timezone
       )
       when is_binary(timezone) do
    with {:ok, ended_at, _offset} <- DateTime.from_iso8601(session["ended_at"]),
         {:ok, local_end} <- DateTime.shift_zone(ended_at, timezone),
         true <- Date.to_iso8601(DateTime.to_date(local_end)) == session["local_date"] do
      :ok
    else
      {:error, :time_zone_not_found} -> {:error, :invalid_timezone}
      _ -> {:error, :invalid_sleep_day}
    end
  end

  defp validate_sleep_day(%{"session_kind" => "sleep", "time_semantics" => "sleep_day"}, _),
    do: {:error, :invalid_timezone}

  defp validate_sleep_day(_session, _timezone), do: :ok

  defp unique_keys(items) when is_list(items) do
    keys = Enum.map(items, &(is_map(&1) && &1["key"]))

    if Enum.all?(keys, &is_binary/1) and length(keys) == MapSet.size(MapSet.new(keys)),
      do: :ok,
      else: {:error, :duplicate_or_invalid_key}
  end

  defp unique_keys(_), do: {:error, :invalid_collection}

  defp validate_segments(session) do
    with :ok <-
           Enum.reduce_while(session["segments"] || [], :ok, fn segment, :ok ->
             case validate_segment(session, segment) do
               :ok -> {:cont, :ok}
               error -> {:halt, error}
             end
           end),
         :ok <- non_overlapping_sleep_segments(session) do
      :ok
    end
  end

  defp non_overlapping_sleep_segments(%{"session_kind" => "sleep", "segments" => segments}) do
    segments
    |> Enum.map(fn segment ->
      {:ok, started_at, _} = DateTime.from_iso8601(segment["started_at"])
      {:ok, ended_at, _} = DateTime.from_iso8601(segment["ended_at"])
      {started_at, ended_at}
    end)
    |> Enum.sort_by(fn {started_at, _ended_at} -> DateTime.to_unix(started_at, :microsecond) end)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{_first_start, first_end}, {second_start, _second_end}] ->
      DateTime.compare(first_end, second_start) in [:lt, :eq]
    end)
    |> if(do: :ok, else: {:error, :overlapping_segments})
  end

  defp non_overlapping_sleep_segments(_session), do: :ok

  defp validate_segment(session, segment) when is_map(segment) do
    with :ok <- required_string(segment, "key", 256),
         :ok <- segment_kind(session["session_kind"], segment["segment_kind"]),
         :ok <- segment_label(segment["segment_kind"], segment["canonical_label"]),
         :ok <- optional_bounded_string(segment["provider_label"], 256),
         :ok <- interval(segment["started_at"], segment["ended_at"]),
         :ok <- contained_interval(session, segment) do
      :ok
    end
  end

  defp validate_segment(_, _), do: {:error, :invalid_segment}

  defp segment_kind("sleep", "sleep_stage"), do: :ok
  defp segment_kind("workout", "workout_interval"), do: :ok
  defp segment_kind(_, _), do: {:error, :invalid_segment_kind}

  defp segment_label("sleep_stage", label) when label in @sleep_stages, do: :ok
  defp segment_label("workout_interval", label) when label in @workout_segments, do: :ok
  defp segment_label(_, _), do: {:error, :invalid_segment_label}

  defp contained_interval(session, segment) do
    with {:ok, session_start, _} <- DateTime.from_iso8601(session["started_at"]),
         {:ok, session_end, _} <- DateTime.from_iso8601(session["ended_at"]),
         {:ok, segment_start, _} <- DateTime.from_iso8601(segment["started_at"]),
         {:ok, segment_end, _} <- DateTime.from_iso8601(segment["ended_at"]),
         true <- DateTime.compare(segment_start, session_start) in [:eq, :gt],
         true <- DateTime.compare(segment_end, session_end) in [:eq, :lt] do
      :ok
    else
      _ -> {:error, :segment_outside_session}
    end
  end
end
