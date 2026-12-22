defmodule Mcp.Health.LegacyStore do
  @moduledoc false

  alias Mcp.Health.CanonicalHash
  alias Mcp.Repos.Health, as: Repo

  @activity_fields ~w(
    source source_event_id started_at ended_at local_date activity_kind
    active_kcal intensity raw_payload
  )
  @biometric_fields ~w(
    source source_event_id local_date recovery_score hrv_rmssd_ms rhr_bpm
    sleep_minutes sleep_efficiency strain total_kcal_24h raw_payload
  )
  @body_fields ~w(
    source source_event_id measured_at local_date weight_kg body_fat_pct
    fat_free_mass_kg fat_mass_kg muscle_mass_kg bone_mass_kg hydration_kg raw_payload
  )
  @vital_fields ~w(
    source source_event_id measured_at local_date kind systolic_mmhg diastolic_mmhg
    pulse_rate_bpm temperature_c spo2_pct heart_rate_bpm glucose_mg_dl value unit
    notes raw_payload
  )

  def fetch_activity(source, source_event_id) do
    query_one(
      """
      SELECT source, source_event_id, started_at, ended_at, local_date, activity_kind,
             active_kcal, intensity, raw_payload
      FROM activity_events
      WHERE source = ? AND source_event_id = ?
      """,
      [source, source_event_id]
    )
  end

  def fetch_biometric(source, source_event_id) do
    query_one(
      """
      SELECT source, source_event_id, local_date, recovery_score, hrv_rmssd_ms,
             rhr_bpm, sleep_minutes, sleep_efficiency, strain, total_kcal_24h,
             raw_payload
      FROM biometric_daily
      WHERE source = ? AND source_event_id = ?
      """,
      [source, source_event_id]
    )
  end

  def fetch_body(source, source_event_id) do
    query_one(
      """
      SELECT source, source_event_id, measured_at, local_date, weight_kg, body_fat_pct,
             fat_free_mass_kg, fat_mass_kg, muscle_mass_kg, bone_mass_kg,
             hydration_kg, raw_payload
      FROM body_composition
      WHERE source = ? AND source_event_id = ?
      """,
      [source, source_event_id]
    )
  end

  def fetch_vital(source, source_event_id) do
    query_one(
      """
      SELECT source, source_event_id, measured_at, local_date, kind, systolic_mmhg,
             diastolic_mmhg, pulse_rate_bpm, temperature_c, spo2_pct, heart_rate_bpm,
             glucose_mg_dl, value, unit, notes, raw_payload
      FROM vital_measurements
      WHERE source = ? AND source_event_id = ?
      """,
      [source, source_event_id]
    )
  end

  def upsert_activity!(attrs) do
    upsert_result(
      """
      INSERT INTO activity_events
        (source, source_event_id, started_at, ended_at, local_date, activity_kind,
         active_kcal, intensity, raw_payload)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(source, source_event_id) DO UPDATE SET
        started_at=excluded.started_at, ended_at=excluded.ended_at,
        local_date=excluded.local_date, activity_kind=excluded.activity_kind,
        active_kcal=excluded.active_kcal, intensity=excluded.intensity,
        raw_payload=excluded.raw_payload,
        updated_at=CAST(unixepoch('subsec') * 1000 AS INTEGER)
      RETURNING id, (created_at = updated_at) AS inserted
      """,
      [
        attrs["source"],
        attrs["source_event_id"],
        attrs["started_at"],
        attrs["ended_at"],
        attrs["local_date"],
        attrs["activity_kind"],
        attrs["active_kcal"],
        attrs["intensity"],
        raw_json(attrs["raw_payload"])
      ]
    )
  end

  def upsert_biometric!(attrs) do
    upsert_result(
      """
      INSERT INTO biometric_daily
        (source, source_event_id, local_date, recovery_score, hrv_rmssd_ms,
         rhr_bpm, sleep_minutes, sleep_efficiency, strain, total_kcal_24h,
         raw_payload)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(source, source_event_id) DO UPDATE SET
        local_date=excluded.local_date, recovery_score=excluded.recovery_score,
        hrv_rmssd_ms=excluded.hrv_rmssd_ms, rhr_bpm=excluded.rhr_bpm,
        sleep_minutes=excluded.sleep_minutes,
        sleep_efficiency=excluded.sleep_efficiency, strain=excluded.strain,
        total_kcal_24h=excluded.total_kcal_24h,
        raw_payload=excluded.raw_payload,
        updated_at=CAST(unixepoch('subsec') * 1000 AS INTEGER)
      RETURNING id, (created_at = updated_at) AS inserted
      """,
      [
        attrs["source"],
        attrs["source_event_id"],
        attrs["local_date"],
        attrs["recovery_score"],
        attrs["hrv_rmssd_ms"],
        attrs["rhr_bpm"],
        attrs["sleep_minutes"],
        attrs["sleep_efficiency"],
        attrs["strain"],
        attrs["total_kcal_24h"],
        raw_json(attrs["raw_payload"])
      ]
    )
  end

  def upsert_body!(attrs) do
    upsert_result(
      """
      INSERT INTO body_composition
        (source, source_event_id, measured_at, local_date, weight_kg, body_fat_pct,
         fat_free_mass_kg, fat_mass_kg, muscle_mass_kg, bone_mass_kg, hydration_kg,
         raw_payload)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(source, source_event_id) DO UPDATE SET
        measured_at=excluded.measured_at, local_date=excluded.local_date,
        weight_kg=excluded.weight_kg, body_fat_pct=excluded.body_fat_pct,
        fat_free_mass_kg=excluded.fat_free_mass_kg, fat_mass_kg=excluded.fat_mass_kg,
        muscle_mass_kg=excluded.muscle_mass_kg, bone_mass_kg=excluded.bone_mass_kg,
        hydration_kg=excluded.hydration_kg, raw_payload=excluded.raw_payload,
        updated_at=CAST(unixepoch('subsec') * 1000 AS INTEGER)
      RETURNING id, (created_at = updated_at) AS inserted
      """,
      [
        attrs["source"],
        attrs["source_event_id"],
        attrs["measured_at"],
        attrs["local_date"],
        attrs["weight_kg"],
        attrs["body_fat_pct"],
        attrs["fat_free_mass_kg"],
        attrs["fat_mass_kg"],
        attrs["muscle_mass_kg"],
        attrs["bone_mass_kg"],
        attrs["hydration_kg"],
        raw_json(attrs["raw_payload"])
      ]
    )
  end

  def upsert_vital!(attrs) do
    upsert_result(
      """
      INSERT INTO vital_measurements
        (source, source_event_id, measured_at, local_date, kind, systolic_mmhg,
         diastolic_mmhg, pulse_rate_bpm, temperature_c, spo2_pct, heart_rate_bpm,
         glucose_mg_dl, value, unit, notes, raw_payload)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(source, source_event_id) DO UPDATE SET
        measured_at=excluded.measured_at, local_date=excluded.local_date, kind=excluded.kind,
        systolic_mmhg=excluded.systolic_mmhg, diastolic_mmhg=excluded.diastolic_mmhg,
        pulse_rate_bpm=excluded.pulse_rate_bpm, temperature_c=excluded.temperature_c,
        spo2_pct=excluded.spo2_pct, heart_rate_bpm=excluded.heart_rate_bpm,
        glucose_mg_dl=excluded.glucose_mg_dl, value=excluded.value, unit=excluded.unit,
        notes=excluded.notes, raw_payload=excluded.raw_payload,
        updated_at=CAST(unixepoch('subsec') * 1000 AS INTEGER)
      RETURNING id, (created_at = updated_at) AS inserted
      """,
      [
        attrs["source"],
        attrs["source_event_id"],
        attrs["measured_at"],
        attrs["local_date"],
        attrs["kind"],
        attrs["systolic_mmhg"],
        attrs["diastolic_mmhg"],
        attrs["pulse_rate_bpm"],
        attrs["temperature_c"],
        attrs["spo2_pct"],
        attrs["heart_rate_bpm"],
        attrs["glucose_mg_dl"],
        attrs["value"],
        attrs["unit"],
        attrs["notes"],
        raw_json(attrs["raw_payload"])
      ]
    )
  end

  def delete_activity!(source, source_event_id) do
    Repo.query!("DELETE FROM activity_events WHERE source = ? AND source_event_id = ?", [
      source,
      source_event_id
    ])

    :ok
  end

  def delete_biometric!(source, source_event_id) do
    Repo.query!("DELETE FROM biometric_daily WHERE source = ? AND source_event_id = ?", [
      source,
      source_event_id
    ])

    :ok
  end

  def delete_body!(source, source_event_id) do
    Repo.query!("DELETE FROM body_composition WHERE source = ? AND source_event_id = ?", [
      source,
      source_event_id
    ])

    :ok
  end

  def delete_vital!(source, source_event_id) do
    Repo.query!("DELETE FROM vital_measurements WHERE source = ? AND source_event_id = ?", [
      source,
      source_event_id
    ])

    :ok
  end

  def activity_hash(attrs), do: row_hash(attrs, @activity_fields)
  def biometric_hash(attrs), do: row_hash(attrs, @biometric_fields)
  def body_hash(attrs), do: row_hash(attrs, @body_fields, &canonical_withings_payload/1)
  def vital_hash(attrs), do: row_hash(attrs, @vital_fields, &canonical_withings_payload/1)

  defp row_hash(attrs, fields, raw_transform \\ &decode_raw/1) do
    attrs
    |> Map.take(fields)
    |> Enum.map(fn
      {key, value} when key in ~w(started_at ended_at measured_at) ->
        {key, canonical_datetime(value)}

      {key, value}
      when key in ~w(
             active_kcal intensity recovery_score hrv_rmssd_ms rhr_bpm sleep_minutes
             sleep_efficiency strain total_kcal_24h weight_kg body_fat_pct
             fat_free_mass_kg fat_mass_kg muscle_mass_kg bone_mass_kg hydration_kg
             systolic_mmhg diastolic_mmhg pulse_rate_bpm temperature_c spo2_pct
             heart_rate_bpm glucose_mg_dl value
           ) ->
        {key, canonical_number(value)}

      {"raw_payload", value} ->
        {"raw_payload", raw_transform.(value)}

      pair ->
        pair
    end)
    |> Map.new()
    |> CanonicalHash.sha256()
  end

  defp canonical_number(nil), do: nil
  defp canonical_number(value) when is_number(value), do: value * 1.0
  defp canonical_number(value), do: value

  # SQLite stores legacy provider timestamps as text. Older writers emitted
  # whole-second instants with a `.000Z` suffix while the normalized envelope
  # uses the equivalent `Z` form. Ownership protects the instant, not that
  # serialization detail, so compare parseable timestamps at microsecond
  # precision while leaving malformed legacy values fail-closed as-is.
  defp canonical_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime, :microsecond)
      _ -> value
    end
  end

  defp canonical_datetime(value), do: value

  defp raw_json(nil), do: nil
  defp raw_json(value) when is_binary(value), do: value
  defp raw_json(value), do: Jason.encode!(value)

  defp decode_raw(nil), do: nil
  defp decode_raw(value) when is_map(value) or is_list(value), do: value

  defp decode_raw(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> value
    end
  end

  defp decode_raw(value), do: value

  defp canonical_withings_payload(value) do
    case decode_raw(value) do
      %{"measures" => measures} = payload when is_list(measures) ->
        Map.put(payload, "measures", Enum.sort_by(measures, & &1["type"]))

      payload ->
        payload
    end
  end

  defp upsert_result(sql, params) do
    %{rows: [[id, inserted]]} = Repo.query!(sql, params)
    %{"id" => id, "operation" => if(inserted == 1, do: "inserted", else: "updated")}
  end

  defp query_one(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)

    case rows do
      [row] -> columns |> Enum.zip(row) |> Map.new()
      [] -> nil
    end
  end
end
