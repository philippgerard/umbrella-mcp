defmodule Mcp.Health.Whoop.CompatibilityProjection do
  @moduledoc false

  alias Mcp.Health.{CanonicalHash, LegacyStore}
  alias Mcp.Repos.Health, as: Repo

  def project(objects, activated_objects, receipt) do
    activated_ids = MapSet.new(activated_objects, & &1["id"])
    mode = receipt["projection_mode"]

    with {:ok, cycle_objects} <- cycle_projection_objects(objects, mode),
         {:ok, workout_events} <- project_workouts(objects, activated_ids, mode),
         {:ok, cycle_events} <- project_cycle(cycle_objects, activated_ids, mode) do
      {:ok, %{events: workout_events ++ cycle_events}}
    end
  end

  def after_commit(%{events: events}) do
    Enum.each(events, fn {attrs, result} ->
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
      WHERE target_source = 'whoop'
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

  defp project_workouts(objects, activated_ids, mode) do
    objects
    |> Enum.filter(&(&1["resource_kind"] == "whoop.workout"))
    |> Enum.reduce_while({:ok, []}, fn object, {:ok, events} ->
      envelope = object["envelope"]

      cond do
        envelope["operation"] == "delete" ->
          case delete_owned("activity_event", object, workout_event_id(object), mode) do
            :ok -> {:cont, {:ok, events}}
            {:error, _} = error -> {:halt, error}
          end

        mode != "historical_backfill" and
          envelope["payload"]["score_state"] != "SCORED" and
            should_project?(object, activated_ids, mode) ->
          case delete_owned("activity_event", object, workout_event_id(object), mode) do
            :ok -> {:cont, {:ok, events}}
            {:error, _} = error -> {:halt, error}
          end

        envelope["payload"]["score_state"] != "SCORED" ->
          {:cont, {:ok, events}}

        not should_project?(object, activated_ids, mode) ->
          {:cont, {:ok, events}}

        true ->
          attrs = workout_attrs(object)

          case adopt_or_materialize("activity_event", object, [object], attrs, mode) do
            {:ok, _result} -> {:cont, {:ok, events}}
            {:error, _} = error -> {:halt, error}
          end
      end
    end)
  end

  defp cycle_projection_objects(objects, "historical_backfill"), do: {:ok, objects}

  defp cycle_projection_objects(objects, _mode) do
    if Enum.any?(objects, &cycle_related?/1) do
      with {:ok, cycle_id} <- related_cycle_id(objects),
           {:ok, cycle} <- cycle_dependency(objects, cycle_id),
           {:ok, recovery} <- recovery_dependency(objects, cycle),
           {:ok, sleep} <- sleep_dependency(objects, recovery) do
        {:ok, append_dependencies(objects, [cycle, recovery, sleep])}
      end
    else
      {:ok, objects}
    end
  end

  defp related_cycle_id(objects) do
    direct =
      Enum.find_value(objects, fn object ->
        cond do
          object["resource_kind"] == "whoop.cycle" ->
            object["external_id"]

          object["resource_kind"] == "whoop.recovery" ->
            get_in(object, ["envelope", "payload", "cycle_id"]) || object["external_id"]

          cycle_related?(object) ->
            get_in(object, ["envelope", "payload", "cycle_id"])

          true ->
            nil
        end
      end)

    cond do
      not is_nil(direct) ->
        {:ok, external_id_value(direct)}

      true ->
        with {:ok, prior_cycle_id} <- prior_tombstone_cycle_id(objects) do
          case prior_cycle_id || cycle_id_for_sleep(objects) do
            nil -> {:ok, nil}
            cycle_id -> {:ok, external_id_value(cycle_id)}
          end
        end
    end
  end

  defp prior_tombstone_cycle_id(objects) do
    objects
    |> Enum.filter(fn object ->
      cycle_related?(object) and object["envelope"]["operation"] == "delete"
    end)
    |> Enum.reduce_while({:ok, nil}, fn object, {:ok, nil} ->
      case previous_upsert_payload(object) do
        {:ok, %{"cycle_id" => cycle_id}} -> {:halt, {:ok, cycle_id}}
        {:ok, _payload} -> {:cont, {:ok, nil}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp cycle_id_for_sleep(objects) do
    case Enum.find(objects, &(&1["resource_kind"] == "whoop.sleep")) do
      nil ->
        nil

      sleep ->
        query_maps(
          """
          SELECT so.external_id AS cycle_id
          FROM health_source_objects so
          WHERE so.source_instance_id = ? AND so.resource_kind = 'whoop.recovery'
            AND so.operation = 'upsert'
            AND CAST(json_extract(so.envelope_json, '$.payload.sleep_id') AS TEXT) = ?
          ORDER BY so.is_current DESC, so.revision DESC, so.id DESC
          LIMIT 1
          """,
          [sleep["source_instance_id"], sleep["external_id"]]
        )
        |> List.first()
        |> case do
          %{"cycle_id" => cycle_id} -> cycle_id
          _ -> nil
        end
    end
  end

  defp cycle_dependency(_objects, nil), do: {:ok, nil}

  defp cycle_dependency(objects, cycle_id) do
    case Enum.find(objects, &(&1["resource_kind"] == "whoop.cycle")) do
      nil -> load_current_object(source_instance_id(objects), "whoop.cycle", cycle_id)
      cycle -> {:ok, cycle}
    end
  end

  defp recovery_dependency(_objects, nil), do: {:ok, nil}

  defp recovery_dependency(objects, cycle) do
    case Enum.find(objects, fn object ->
           upsert_object?(object, "whoop.recovery") and
             same_external_id?(object["external_id"], cycle["external_id"]) and
             recovery_matches_cycle?(object, cycle)
         end) do
      nil ->
        load_current_object(
          cycle["source_instance_id"],
          "whoop.recovery",
          cycle["external_id"]
        )

      recovery ->
        {:ok, recovery}
    end
  end

  defp sleep_dependency(_objects, nil), do: {:ok, nil}

  defp sleep_dependency(objects, recovery) do
    sleep_id = get_in(recovery, ["envelope", "payload", "sleep_id"])

    incoming =
      Enum.find(objects, fn object ->
        upsert_object?(object, "whoop.sleep") and
          same_external_id?(object["external_id"], sleep_id)
      end)

    case {incoming, external_id_value(sleep_id)} do
      {sleep, _sleep_id} when not is_nil(sleep) ->
        {:ok, sleep}

      {nil, ""} ->
        {:ok, nil}

      {nil, sleep_id} ->
        load_current_object(recovery["source_instance_id"], "whoop.sleep", sleep_id)
    end
  end

  defp load_current_object(source_instance_id, resource_kind, external_id) do
    load_source_object(
      """
      SELECT so.id, so.source_instance_id, so.resource_kind, so.external_id, so.revision,
             so.mapping_version, so.operation, so.source_hash, so.payload_hash,
             so.unmapped_count, so.envelope_json
      FROM health_source_objects so
      WHERE so.source_instance_id = ? AND so.resource_kind = ? AND so.external_id = ?
        AND so.operation = 'upsert' AND so.is_current = 1
      LIMIT 1
      """,
      [source_instance_id, resource_kind, external_id_value(external_id)]
    )
  end

  defp load_source_object(sql, params) do
    case query_maps(sql, params) do
      [] -> {:ok, nil}
      [row] -> decode_source_object(row)
    end
  end

  defp decode_source_object(row) do
    case Jason.decode(row["envelope_json"]) do
      {:ok, envelope} when is_map(envelope) -> {:ok, Map.put(row, "envelope", envelope)}
      _ -> {:error, :stored_envelope_decode_failed}
    end
  end

  defp previous_upsert_payload(object) do
    query_maps(
      """
      SELECT envelope_json
      FROM health_source_objects
      WHERE source_instance_id = ? AND resource_kind = ? AND external_id = ?
        AND operation = 'upsert' AND id != ?
      ORDER BY revision DESC, mapping_version DESC, id DESC
      LIMIT 1
      """,
      [
        object["source_instance_id"],
        object["resource_kind"],
        object["external_id"],
        object["id"]
      ]
    )
    |> case do
      [] ->
        {:ok, nil}

      [%{"envelope_json" => envelope_json}] ->
        case Jason.decode(envelope_json) do
          {:ok, %{"payload" => payload}} when is_map(payload) -> {:ok, payload}
          _ -> {:error, :stored_envelope_decode_failed}
        end
    end
  end

  defp append_dependencies(objects, dependencies) do
    Enum.reduce(dependencies, objects, fn
      nil, acc ->
        acc

      dependency, acc ->
        if Enum.any?(acc, &(&1["id"] == dependency["id"])),
          do: acc,
          else: acc ++ [dependency]
    end)
  end

  defp source_instance_id([object | _objects]), do: object["source_instance_id"]

  defp cycle_related?(object),
    do: object["resource_kind"] in ~w(whoop.cycle whoop.recovery whoop.sleep)

  defp project_cycle(objects, activated_ids, mode) do
    case Enum.find(objects, &(&1["resource_kind"] == "whoop.cycle")) do
      nil ->
        {:ok, []}

      cycle ->
        envelope = cycle["envelope"]

        cond do
          envelope["operation"] == "delete" ->
            case delete_owned("biometric_daily", cycle, cycle_event_id(cycle), mode) do
              :ok -> {:ok, []}
              {:error, _} = error -> error
            end

          mode != "historical_backfill" and
            envelope["payload"]["score_state"] != "SCORED" and
              should_project?(cycle, activated_ids, mode) ->
            case delete_owned("biometric_daily", cycle, cycle_event_id(cycle), mode) do
              :ok -> {:ok, []}
              {:error, _} = error -> error
            end

          envelope["payload"]["score_state"] != "SCORED" ->
            {:ok, []}

          not Enum.any?(objects, &should_project?(&1, activated_ids, mode)) ->
            {:ok, []}

          true ->
            attrs = cycle_attrs(cycle, objects)

            case adopt_or_materialize("biometric_daily", cycle, objects, attrs, mode) do
              {:ok, nil} -> {:ok, []}
              {:ok, result} -> {:ok, [{attrs, result}]}
              {:error, _} = error -> error
            end
        end
    end
  end

  defp should_project?(object, activated_ids, "historical_backfill"),
    do: MapSet.member?(activated_ids, object["id"])

  defp should_project?(object, activated_ids, _mode),
    do: MapSet.member?(activated_ids, object["id"])

  defp workout_attrs(object) do
    envelope = object["envelope"]
    session = Enum.find(envelope["sessions"], &(&1["key"] == "workout")) || %{}
    strain = assessment_value(envelope, "workout_strain")

    %{
      "source" => "whoop",
      "source_event_id" => workout_event_id(object),
      "started_at" => envelope["started_at"],
      "ended_at" => envelope["ended_at"],
      "local_date" => envelope["local_date"],
      "activity_kind" => session["canonical_type"] || "other",
      "active_kcal" => observation_value(envelope, "active_energy"),
      "intensity" => intensity(strain),
      "raw_payload" => envelope["payload"]
    }
  end

  defp cycle_attrs(cycle, objects) do
    envelope = cycle["envelope"]

    recovery =
      Enum.find(objects, fn object ->
        upsert_object?(object, "whoop.recovery") and
          same_external_id?(
            get_in(object, ["envelope", "payload", "cycle_id"]),
            cycle["external_id"]
          )
      end)

    recovery_sleep_id = recovery && get_in(recovery, ["envelope", "payload", "sleep_id"])

    sleep =
      recovery &&
        Enum.find(objects, fn object ->
          upsert_object?(object, "whoop.sleep") and
            same_external_id?(object["external_id"], recovery_sleep_id)
        end)

    recovery_envelope = recovery && recovery["envelope"]
    sleep_envelope = sleep && sleep["envelope"]

    raw_recovery = scored_payload(recovery_envelope)
    raw_sleep = if(raw_recovery, do: scored_payload(sleep_envelope), else: nil)
    projected_sleep = if(raw_sleep, do: sleep_envelope, else: nil)

    %{
      "source" => "whoop",
      "source_event_id" => cycle_event_id(cycle),
      "local_date" =>
        (projected_sleep && projected_sleep["local_date"]) || envelope["local_date"],
      "recovery_score" => assessment_value(recovery_envelope, "recovery"),
      "hrv_rmssd_ms" => observation_value(recovery_envelope, "hrv_rmssd"),
      "rhr_bpm" => observation_value(recovery_envelope, "resting_heart_rate"),
      "sleep_minutes" => rounded(observation_value(projected_sleep, "in_bed_duration")),
      "sleep_efficiency" => observation_value(projected_sleep, "sleep_efficiency"),
      "strain" => assessment_value(envelope, "cycle_strain"),
      "total_kcal_24h" => observation_value(envelope, "total_energy"),
      "raw_payload" => %{
        "cycle" => envelope["payload"],
        "recovery" => raw_recovery,
        "sleep" => raw_sleep
      }
    }
  end

  defp adopt_or_materialize(target_kind, owner, inputs, attrs, mode) do
    source = attrs["source"]
    event_id = attrs["source_event_id"]
    row = fetch_target(target_kind, source, event_id)
    ownership = fetch_ownership(target_kind, source, event_id)
    current_hash = row && target_hash(target_kind, row)
    compatibility_attrs = compatibility_attrs(mode, target_kind, row, attrs, current_hash)
    planned_hash = target_hash(target_kind, compatibility_attrs)
    owner_key = owner_key(owner)
    input_hash = input_hash(inputs)

    cond do
      mode == "historical_backfill" and is_nil(row) ->
        {:error, :legacy_row_missing}

      mode == "historical_backfill" and current_hash != planned_hash ->
        {:error, :legacy_projection_drift}

      is_nil(ownership) and not is_nil(row) and current_hash == planned_hash ->
        insert_ownership!(
          target_kind,
          source,
          event_id,
          owner,
          owner_key,
          input_hash,
          planned_hash
        )

        {:ok, nil}

      is_nil(ownership) and not is_nil(row) ->
        {:error, :legacy_projection_drift}

      is_nil(ownership) ->
        result = upsert_target!(target_kind, compatibility_attrs)

        insert_ownership!(
          target_kind,
          source,
          event_id,
          owner,
          owner_key,
          input_hash,
          planned_hash
        )

        {:ok, maybe_event(mode, result)}

      not ownership_matches?(ownership, owner, owner_key) ->
        {:error, :legacy_projection_collision}

      is_nil(row) or current_hash != ownership["target_row_hash"] ->
        {:error, :legacy_projection_drift}

      current_hash == planned_hash ->
        update_ownership!(ownership["id"], input_hash, planned_hash, owner["mapping_version"])
        {:ok, nil}

      true ->
        result = upsert_target!(target_kind, compatibility_attrs)
        update_ownership!(ownership["id"], input_hash, planned_hash, owner["mapping_version"])
        {:ok, maybe_event(mode, result)}
    end
  end

  defp maybe_event("live", result), do: result
  defp maybe_event(_mode, _result), do: nil

  # Pilates was intentionally reclassified from mobility to strength after
  # some historical compatibility rows had fallen outside WHOOP's sync
  # lookback. Historical projection keeps that exact old representation for
  # both first adoption and retries. Normalized reads use the current mapping;
  # a later live projection can update compatibility to strength.
  defp compatibility_attrs("historical_backfill", target_kind, row, attrs, current_hash) do
    if known_historical_transition?(target_kind, row, attrs, current_hash),
      do: Map.put(attrs, "activity_kind", "mobility"),
      else: attrs
  end

  defp compatibility_attrs(_mode, _target_kind, _row, attrs, _current_hash), do: attrs

  defp known_historical_transition?(
         "activity_event",
         %{"activity_kind" => "mobility"} = row,
         %{"activity_kind" => "strength"} = attrs,
         current_hash
       )
       when is_binary(current_hash) do
    sport_name(row["raw_payload"]) == "pilates" and
      sport_name(attrs["raw_payload"]) == "pilates" and
      LegacyStore.activity_hash(Map.put(attrs, "activity_kind", "mobility")) == current_hash
  end

  defp known_historical_transition?(_target_kind, _row, _attrs, _current_hash), do: false

  defp sport_name(%{"sport_name" => sport_name}), do: sport_name

  defp sport_name(raw_payload) when is_binary(raw_payload) do
    case Jason.decode(raw_payload) do
      {:ok, %{"sport_name" => sport_name}} -> sport_name
      _ -> nil
    end
  end

  defp sport_name(_raw_payload), do: nil

  defp delete_owned(target_kind, owner, event_id, _mode) do
    source = "whoop"
    ownership = fetch_ownership(target_kind, source, event_id)
    row = fetch_target(target_kind, source, event_id)

    cond do
      is_nil(ownership) and is_nil(row) ->
        :ok

      is_nil(ownership) ->
        {:error, :legacy_projection_collision}

      not ownership_matches?(ownership, owner, owner_key(owner)) ->
        {:error, :legacy_projection_collision}

      is_nil(row) or target_hash(target_kind, row) != ownership["target_row_hash"] ->
        {:error, :legacy_projection_drift}

      true ->
        delete_target!(target_kind, source, event_id)

        Repo.query!("DELETE FROM health_legacy_projection_ownership WHERE id = ?", [
          ownership["id"]
        ])

        :ok
    end
  end

  defp fetch_target("activity_event", source, event_id),
    do: LegacyStore.fetch_activity(source, event_id)

  defp fetch_target("biometric_daily", source, event_id),
    do: LegacyStore.fetch_biometric(source, event_id)

  defp target_hash("activity_event", attrs), do: LegacyStore.activity_hash(attrs)
  defp target_hash("biometric_daily", attrs), do: LegacyStore.biometric_hash(attrs)

  defp upsert_target!("activity_event", attrs), do: LegacyStore.upsert_activity!(attrs)
  defp upsert_target!("biometric_daily", attrs), do: LegacyStore.upsert_biometric!(attrs)

  defp delete_target!("activity_event", source, event_id),
    do: LegacyStore.delete_activity!(source, event_id)

  defp delete_target!("biometric_daily", source, event_id),
    do: LegacyStore.delete_biometric!(source, event_id)

  defp fetch_ownership(target_kind, source, event_id) do
    query_maps(
      """
      SELECT id, source_instance_id, owner_key, input_hash, target_row_hash, mapping_version
      FROM health_legacy_projection_ownership
      WHERE target_kind = ? AND target_source = ? AND target_event_id = ?
      """,
      [target_kind, source, event_id]
    )
    |> List.first()
  end

  defp insert_ownership!(target_kind, source, event_id, owner, owner_key, input_hash, row_hash) do
    Repo.query!(
      """
      INSERT INTO health_legacy_projection_ownership (
        target_kind, target_source, target_event_id, source_instance_id,
        owner_key, input_hash, target_row_hash, mapping_version
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        target_kind,
        source,
        event_id,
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

  defp owner_key(object),
    do: "#{object["resource_kind"]}:#{object["external_id"]}"

  defp input_hash(objects) do
    objects
    |> Enum.map(fn object ->
      Map.take(
        object,
        ~w(id resource_kind external_id revision mapping_version source_hash payload_hash)
      )
    end)
    |> Enum.sort_by(&[&1["resource_kind"], &1["external_id"]])
    |> CanonicalHash.sha256()
  end

  defp workout_event_id(object), do: "whoop-workout-#{object["external_id"]}"
  defp cycle_event_id(object), do: "whoop-cycle-#{object["external_id"]}"

  defp upsert_object?(object, resource_kind) do
    object["resource_kind"] == resource_kind and object["envelope"]["operation"] == "upsert"
  end

  defp recovery_matches_cycle?(recovery, cycle) do
    same_external_id?(
      get_in(recovery, ["envelope", "payload", "cycle_id"]),
      cycle["external_id"]
    )
  end

  defp same_external_id?(left, right),
    do: external_id_value(left) != "" and external_id_value(left) == external_id_value(right)

  defp external_id_value(value) when is_binary(value), do: value
  defp external_id_value(value) when is_integer(value), do: Integer.to_string(value)
  defp external_id_value(_value), do: ""

  defp observation_value(nil, _key), do: nil

  defp observation_value(envelope, key) do
    case Enum.find(envelope["observations"] || [], &(&1["key"] == key)) do
      %{"value" => value} -> value
      _ -> nil
    end
  end

  defp assessment_value(nil, _key), do: nil

  defp assessment_value(envelope, key) do
    case Enum.find(envelope["assessments"] || [], &(&1["key"] == key)) do
      %{"state" => state, "value" => value} when state in ~w(available calibrating) -> value
      _ -> nil
    end
  end

  defp scored_payload(%{"payload" => %{"score_state" => "SCORED"} = payload}), do: payload
  defp scored_payload(_), do: nil

  defp intensity(value) when is_number(value), do: max(0.0, min(1.0, value / 21))
  defp intensity(_), do: nil

  defp rounded(value) when is_number(value), do: round(value)
  defp rounded(_), do: nil

  defp query_maps(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end
end
