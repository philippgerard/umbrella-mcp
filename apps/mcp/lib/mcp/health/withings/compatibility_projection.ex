defmodule Mcp.Health.Withings.CompatibilityProjection do
  @moduledoc false

  alias Mcp.Health.{CanonicalHash, LegacyStore}
  alias Mcp.Repos.Health, as: Repo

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

  def project(objects, activated_objects, receipt) do
    activated_ids = MapSet.new(activated_objects, & &1["id"])
    mode = receipt["projection_mode"]

    objects
    |> Enum.filter(&(&1["resource_kind"] in ~w(withings.measure_group withings.sleep_summary)))
    |> Enum.reduce_while({:ok, %{body: [], biometric: []}}, fn object, {:ok, events} ->
      if MapSet.member?(activated_ids, object["id"]) do
        with {:ok, targets} <- desired_targets(object),
             {:ok, object_events} <- reconcile(object, targets, mode) do
          {:cont, {:ok, merge_events(events, object_events)}}
        else
          {:error, _} = error -> {:halt, error}
        end
      else
        {:cont, {:ok, events}}
      end
    end)
  end

  def after_commit(%{body: body_events, biometric: biometric_events}) do
    Enum.each(body_events, fn {attrs, result} ->
      Mcp.Health.emit_body_measured(attrs, result)
    end)

    Enum.each(biometric_events, fn {attrs, result} ->
      Mcp.Health.emit_biometric_recorded(attrs, result)
    end)

    :ok
  end

  def after_commit(_), do: :ok

  @doc false
  def audit_owned_targets do
    query_maps(
      """
      SELECT target_kind, target_source, target_event_id, target_row_hash
      FROM health_legacy_projection_ownership
      WHERE target_source = 'withings'
      ORDER BY target_kind, target_event_id
      """,
      []
    )
    |> Enum.reduce_while(:ok, fn ownership, :ok ->
      row =
        fetch_target(
          ownership["target_kind"],
          ownership["target_source"],
          ownership["target_event_id"]
        )

      if row &&
           target_hash(ownership["target_kind"], row) == ownership["target_row_hash"] do
        {:cont, :ok}
      else
        {:halt, {:error, :legacy_projection_drift}}
      end
    end)
  end

  defp desired_targets(%{"envelope" => %{"operation" => "delete"}}), do: {:ok, []}

  defp desired_targets(%{"resource_kind" => "withings.measure_group"} = object) do
    {:ok, measure_targets(object)}
  rescue
    _ -> {:error, :invalid_compatibility_projection}
  end

  defp desired_targets(%{"resource_kind" => "withings.sleep_summary"} = object) do
    {:ok, [sleep_target(object)]}
  rescue
    _ -> {:error, :invalid_compatibility_projection}
  end

  defp desired_targets(_), do: {:error, :invalid_compatibility_projection}

  defp reconcile(owner, targets, mode) do
    with {:ok, events} <- materialize_targets(owner, targets, mode),
         :ok <- remove_obsolete_targets(owner, targets) do
      {:ok, events}
    end
  end

  defp materialize_targets(owner, targets, mode) do
    Enum.reduce_while(targets, {:ok, %{body: [], biometric: []}}, fn target, {:ok, events} ->
      case adopt_or_materialize(target, owner, mode) do
        {:ok, nil} ->
          {:cont, {:ok, events}}

        {:ok, result} ->
          {:cont, {:ok, add_event(events, target, result)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp remove_obsolete_targets(owner, desired) do
    desired_keys = MapSet.new(desired, &[&1.kind, &1.event_id])

    owner_ownerships(owner)
    |> Enum.reduce_while(:ok, fn ownership, :ok ->
      if MapSet.member?(desired_keys, [ownership["target_kind"], ownership["target_event_id"]]) do
        {:cont, :ok}
      else
        case delete_owned(ownership, owner) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end
    end)
  end

  defp measure_targets(object) do
    envelope = object["envelope"]
    group = envelope["payload"]
    measures = group["measures"] || []
    by_type = Map.new(measures, &{&1["type"], decode(&1)})
    has_bp = Enum.any?([@systolic, @diastolic], &Map.has_key?(by_type, &1))

    []
    |> maybe_body_target(object, by_type)
    |> maybe_bp_target(object, by_type, has_bp)
    |> maybe_single_target(
      object,
      by_type,
      @body_temperature,
      "body_temperature",
      "temperature_c",
      "°C",
      "bodytemp"
    )
    |> maybe_single_target(
      object,
      by_type,
      @skin_temperature,
      "skin_temperature",
      "temperature_c",
      "°C",
      "skintemp"
    )
    |> maybe_generic_temperature_target(object, by_type)
    |> maybe_single_target(object, by_type, @spo2, "spo2", "spo2_pct", "%", "spo2")
    |> maybe_spot_hr_target(object, by_type, has_bp)
    |> add_unknown_targets(object, measures)
  end

  defp maybe_body_target(targets, object, by_type) do
    if Enum.any?(@body_types, &Map.has_key?(by_type, &1)) do
      targets ++
        [
          target(
            "body_composition",
            "withings-grp-#{object["external_id"]}",
            %{
              "source" => "withings",
              "source_event_id" => "withings-grp-#{object["external_id"]}",
              "measured_at" => object["envelope"]["started_at"],
              "local_date" => object["envelope"]["local_date"],
              "weight_kg" => by_type[@weight],
              "body_fat_pct" => by_type[@fat_ratio],
              "fat_free_mass_kg" => by_type[@fat_free_mass],
              "fat_mass_kg" => by_type[@fat_mass],
              "muscle_mass_kg" => by_type[@muscle_mass],
              "bone_mass_kg" => by_type[@bone_mass],
              "hydration_kg" => by_type[@hydration],
              "raw_payload" => object["envelope"]["payload"]
            },
            :body
          )
        ]
    else
      targets
    end
  end

  defp maybe_bp_target(targets, _object, _by_type, false), do: targets

  defp maybe_bp_target(targets, object, by_type, true) do
    event_id = "withings-grp-#{object["external_id"]}-bp"

    targets ++
      [
        target(
          "vital_measurement",
          event_id,
          vital_attrs(object, event_id, "blood_pressure", %{
            "systolic_mmhg" => by_type[@systolic],
            "diastolic_mmhg" => by_type[@diastolic],
            "pulse_rate_bpm" => by_type[@heart_pulse]
          }),
          nil
        )
      ]
  end

  defp maybe_single_target(targets, object, by_type, type, kind, column, unit, suffix) do
    case Map.fetch(by_type, type) do
      :error ->
        targets

      {:ok, value} ->
        event_id = "withings-grp-#{object["external_id"]}-#{suffix}"

        targets ++
          [
            target(
              "vital_measurement",
              event_id,
              vital_attrs(object, event_id, kind, %{column => value, "unit" => unit}),
              nil
            )
          ]
    end
  end

  defp maybe_generic_temperature_target(targets, object, by_type) do
    if Map.has_key?(by_type, @temperature) and not Map.has_key?(by_type, @body_temperature) do
      maybe_single_target(
        targets,
        object,
        by_type,
        @temperature,
        "body_temperature",
        "temperature_c",
        "°C",
        "temp"
      )
    else
      targets
    end
  end

  defp maybe_spot_hr_target(targets, _object, _by_type, true), do: targets

  defp maybe_spot_hr_target(targets, object, by_type, false) do
    maybe_single_target(
      targets,
      object,
      by_type,
      @heart_pulse,
      "heart_rate_spot",
      "heart_rate_bpm",
      "bpm",
      "hr"
    )
  end

  defp add_unknown_targets(targets, object, measures) do
    measures
    |> Enum.reject(&(&1["type"] in @known_types))
    |> Enum.reduce(targets, fn measure, acc ->
      event_id = "withings-grp-#{object["external_id"]}-meas-#{measure["type"]}"

      attrs =
        vital_attrs(object, event_id, "other", %{
          "value" => decode(measure),
          "notes" =>
            "Withings meastype #{measure["type"]} (raw value=#{measure["value"]}, unit=#{measure["unit"]})"
        })

      acc ++ [target("vital_measurement", event_id, attrs, nil)]
    end)
  end

  defp vital_attrs(object, event_id, kind, values) do
    Map.merge(
      %{
        "source" => "withings",
        "source_event_id" => event_id,
        "measured_at" => object["envelope"]["started_at"],
        "local_date" => object["envelope"]["local_date"],
        "kind" => kind,
        "systolic_mmhg" => nil,
        "diastolic_mmhg" => nil,
        "pulse_rate_bpm" => nil,
        "temperature_c" => nil,
        "spo2_pct" => nil,
        "heart_rate_bpm" => nil,
        "glucose_mg_dl" => nil,
        "value" => nil,
        "unit" => nil,
        "notes" => nil,
        "raw_payload" => object["envelope"]["payload"]
      },
      values
    )
  end

  defp sleep_target(object) do
    envelope = object["envelope"]
    event_id = "withings-sleep-#{object["external_id"]}"

    target(
      "biometric_daily",
      event_id,
      %{
        "source" => "withings",
        "source_event_id" => event_id,
        "local_date" => envelope["local_date"],
        "recovery_score" => assessment_value(envelope, "sleep_score"),
        "hrv_rmssd_ms" => nil,
        "rhr_bpm" => nil,
        "sleep_minutes" => rounded(observation_value(envelope, "sleep_duration")),
        "sleep_efficiency" => observation_value(envelope, "sleep_efficiency"),
        "strain" => nil,
        "total_kcal_24h" => nil,
        "raw_payload" => envelope["payload"]
      },
      :biometric
    )
  end

  defp target(kind, event_id, attrs, event),
    do: %{kind: kind, event_id: event_id, attrs: attrs, event: event}

  defp adopt_or_materialize(target, owner, mode) do
    source = target.attrs["source"]
    row = fetch_target(target.kind, source, target.event_id)
    ownership = fetch_ownership(target.kind, source, target.event_id)
    planned_hash = target_hash(target.kind, target.attrs)
    current_hash = row && target_hash(target.kind, row)
    owner_key = owner_key(owner)
    input_hash = input_hash(owner)

    cond do
      mode == "historical_backfill" and is_nil(row) ->
        {:error, :legacy_row_missing}

      mode == "historical_backfill" and current_hash != planned_hash ->
        {:error, :legacy_projection_drift}

      is_nil(ownership) and not is_nil(row) and current_hash == planned_hash ->
        insert_ownership!(target, owner, owner_key, input_hash, planned_hash)
        {:ok, nil}

      is_nil(ownership) and not is_nil(row) ->
        {:error, :legacy_projection_drift}

      is_nil(ownership) ->
        result = upsert_target!(target.kind, target.attrs)
        insert_ownership!(target, owner, owner_key, input_hash, planned_hash)
        {:ok, maybe_event(mode, result)}

      not ownership_matches?(ownership, owner, owner_key) ->
        {:error, :legacy_projection_collision}

      is_nil(row) or current_hash != ownership["target_row_hash"] ->
        {:error, :legacy_projection_drift}

      current_hash == planned_hash ->
        update_ownership!(ownership["id"], input_hash, planned_hash, owner["mapping_version"])
        {:ok, nil}

      true ->
        result = upsert_target!(target.kind, target.attrs)
        update_ownership!(ownership["id"], input_hash, planned_hash, owner["mapping_version"])
        {:ok, maybe_event(mode, result)}
    end
  end

  defp maybe_event("live", result), do: result
  defp maybe_event(_mode, _result), do: nil

  defp delete_owned(ownership, owner) do
    row =
      fetch_target(
        ownership["target_kind"],
        ownership["target_source"],
        ownership["target_event_id"]
      )

    cond do
      not ownership_matches?(ownership, owner, owner_key(owner)) ->
        {:error, :legacy_projection_collision}

      is_nil(row) or
          target_hash(ownership["target_kind"], row) != ownership["target_row_hash"] ->
        {:error, :legacy_projection_drift}

      true ->
        delete_target!(
          ownership["target_kind"],
          ownership["target_source"],
          ownership["target_event_id"]
        )

        Repo.query!("DELETE FROM health_legacy_projection_ownership WHERE id = ?", [
          ownership["id"]
        ])

        :ok
    end
  end

  defp fetch_target("body_composition", source, event_id),
    do: LegacyStore.fetch_body(source, event_id)

  defp fetch_target("vital_measurement", source, event_id),
    do: LegacyStore.fetch_vital(source, event_id)

  defp fetch_target("biometric_daily", source, event_id),
    do: LegacyStore.fetch_biometric(source, event_id)

  defp target_hash("body_composition", attrs), do: LegacyStore.body_hash(attrs)
  defp target_hash("vital_measurement", attrs), do: LegacyStore.vital_hash(attrs)
  defp target_hash("biometric_daily", attrs), do: LegacyStore.biometric_hash(attrs)

  defp upsert_target!("body_composition", attrs), do: LegacyStore.upsert_body!(attrs)
  defp upsert_target!("vital_measurement", attrs), do: LegacyStore.upsert_vital!(attrs)
  defp upsert_target!("biometric_daily", attrs), do: LegacyStore.upsert_biometric!(attrs)

  defp delete_target!("body_composition", source, event_id),
    do: LegacyStore.delete_body!(source, event_id)

  defp delete_target!("vital_measurement", source, event_id),
    do: LegacyStore.delete_vital!(source, event_id)

  defp delete_target!("biometric_daily", source, event_id),
    do: LegacyStore.delete_biometric!(source, event_id)

  defp fetch_ownership(target_kind, source, event_id) do
    query_maps(
      """
      SELECT id, target_kind, target_source, target_event_id, source_instance_id,
             owner_key, input_hash, target_row_hash, mapping_version
      FROM health_legacy_projection_ownership
      WHERE target_kind = ? AND target_source = ? AND target_event_id = ?
      """,
      [target_kind, source, event_id]
    )
    |> List.first()
  end

  defp owner_ownerships(owner) do
    query_maps(
      """
      SELECT id, target_kind, target_source, target_event_id, source_instance_id,
             owner_key, input_hash, target_row_hash, mapping_version
      FROM health_legacy_projection_ownership
      WHERE source_instance_id = ? AND owner_key = ?
      ORDER BY target_kind, target_event_id
      """,
      [owner["source_instance_id"], owner_key(owner)]
    )
  end

  defp insert_ownership!(target, owner, owner_key, input_hash, row_hash) do
    Repo.query!(
      """
      INSERT INTO health_legacy_projection_ownership (
        target_kind, target_source, target_event_id, source_instance_id,
        owner_key, input_hash, target_row_hash, mapping_version
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        target.kind,
        target.attrs["source"],
        target.event_id,
        owner["source_instance_id"],
        owner_key,
        input_hash,
        row_hash,
        owner["mapping_version"]
      ]
    )
  end

  defp update_ownership!(id, input_hash, row_hash, mapping_version) do
    Repo.query!(
      """
      UPDATE health_legacy_projection_ownership
      SET input_hash = ?, target_row_hash = ?, mapping_version = ?,
          updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
      WHERE id = ?
      """,
      [input_hash, row_hash, mapping_version, id]
    )
  end

  defp ownership_matches?(ownership, owner, owner_key) do
    ownership["source_instance_id"] == owner["source_instance_id"] and
      ownership["owner_key"] == owner_key
  end

  defp owner_key(object), do: "#{object["resource_kind"]}:#{object["external_id"]}"

  defp input_hash(object) do
    object
    |> Map.take(
      ~w(id resource_kind external_id revision mapping_version source_hash payload_hash)
    )
    |> CanonicalHash.sha256()
  end

  defp add_event(events, %{event: :body, attrs: attrs}, result),
    do: Map.update!(events, :body, &(&1 ++ [{attrs, result}]))

  defp add_event(events, %{event: :biometric, attrs: attrs}, result),
    do: Map.update!(events, :biometric, &(&1 ++ [{attrs, result}]))

  defp add_event(events, _target, _result), do: events

  defp merge_events(left, right) do
    %{
      body: left.body ++ right.body,
      biometric: left.biometric ++ right.biometric
    }
  end

  defp observation_value(envelope, key) do
    case Enum.find(envelope["observations"] || [], &(&1["key"] == key)) do
      %{"value" => value} -> value
      _ -> nil
    end
  end

  defp assessment_value(envelope, key) do
    case Enum.find(envelope["assessments"] || [], &(&1["key"] == key)) do
      %{"state" => state, "value" => value} when state in ~w(available calibrating) -> value
      _ -> nil
    end
  end

  defp rounded(value) when is_number(value), do: round(value)
  defp rounded(_), do: nil

  defp decode(%{"value" => value, "unit" => unit}), do: value * :math.pow(10, unit)

  defp query_maps(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end
end
