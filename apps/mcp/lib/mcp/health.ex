defmodule Mcp.Health do
  @moduledoc """
  Health context (ported from the earlier TypeScript server): wide concept tables + a stable
  `daily_summary` contract. Idempotent upserts on (source, source_event_id).
  Schema preserved so the live SQLite file is adoptable in place.

  Provider adapters and the provider-neutral evidence pipeline live under this
  context. Existing public reads retain the wide-table compatibility contract
  while adapters and consumers migrate independently. Biometric source
  identifiers are preserved exactly but must be 1..80 bytes of lower-case,
  code-safe ASCII provenance characters.
  """
  alias Mcp.Repos.Health, as: Repo

  @activity_kinds ~w(strength cardio_steady cardio_intense hiit mobility walking other)
  @vital_kinds ~w(blood_pressure body_temperature skin_temperature spo2 heart_rate_spot glucose other)
  @provider_managed_sources ~w(whoop withings)
  @biometric_source_pattern ~r/\A[a-z0-9][a-z0-9_.:-]*\z/

  def activity_kinds, do: @activity_kinds
  def vital_kinds, do: @vital_kinds
  def provider_managed_source?(source), do: source in @provider_managed_sources

  @doc "Whether a biometric source is a bounded code-safe provenance identifier."
  def valid_biometric_source?(source) when is_binary(source) do
    byte_size(source) in 1..80 and Regex.match?(@biometric_source_pattern, source)
  end

  def valid_biometric_source?(_source), do: false

  defdelegate report_symptom(params, caller), to: Mcp.Health.Symptoms, as: :report
  defdelegate observe_symptom(params, caller), to: Mcp.Health.Symptoms, as: :observe
  defdelegate get_symptoms(params), to: Mcp.Health.Symptoms, as: :list

  def review_symptom(id, status, caller, params \\ %{}),
    do: Mcp.Health.Symptoms.review(id, status, caller, params)

  defdelegate symptom_summary(date \\ nil), to: Mcp.Health.Symptoms, as: :summary
  defdelegate symptom_taxonomy(), to: Mcp.Health.Symptoms, as: :taxonomy

  # ── timezone / local_date ───────────────────────────────────────────────────

  def tz, do: Application.get_env(:mcp, :local_tz, "Etc/UTC")

  def local_date(iso, tz \\ nil) do
    {:ok, dt, _} = DateTime.from_iso8601(iso)
    dt |> DateTime.shift_zone!(tz || tz()) |> DateTime.to_date() |> Date.to_iso8601()
  end

  def today_local(tz \\ nil) do
    DateTime.utc_now()
    |> DateTime.shift_zone!(tz || tz())
    |> DateTime.to_date()
    |> Date.to_iso8601()
  end

  # ── upserts ─────────────────────────────────────────────────────────────────

  def upsert_activity(a, opts \\ []) do
    with :ok <- allow_compatibility_write(a, opts) do
      ld = a["local_date"] || local_date(a["started_at"])

      upsert_result(
        """
        INSERT INTO activity_events
          (source, source_event_id, started_at, ended_at, local_date, activity_kind, active_kcal, intensity, raw_payload)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(source, source_event_id) DO UPDATE SET
          started_at=excluded.started_at, ended_at=excluded.ended_at, local_date=excluded.local_date,
          activity_kind=excluded.activity_kind, active_kcal=excluded.active_kcal, intensity=excluded.intensity,
          raw_payload=excluded.raw_payload, updated_at=CAST(unixepoch('subsec')*1000 AS INTEGER)
        RETURNING id, (created_at = updated_at) AS inserted
        """,
        [
          a["source"],
          a["source_event_id"],
          a["started_at"],
          a["ended_at"],
          ld,
          a["activity_kind"],
          a["active_kcal"],
          a["intensity"],
          raw(a)
        ]
      )
      |> Map.put("local_date", ld)
    end
  end

  def upsert_biometric_daily(a, opts \\ []) do
    with :ok <- validate_biometric_source(a["source"]),
         :ok <- allow_compatibility_write(a, opts) do
      seid = a["source_event_id"] || "#{a["source"]}-daily-#{a["local_date"]}"

      result =
        upsert_result(
          """
          INSERT INTO biometric_daily
            (source, source_event_id, local_date, recovery_score, hrv_rmssd_ms, rhr_bpm, sleep_minutes, sleep_efficiency, strain, total_kcal_24h, raw_payload)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(source, source_event_id) DO UPDATE SET
            local_date=excluded.local_date, recovery_score=excluded.recovery_score, hrv_rmssd_ms=excluded.hrv_rmssd_ms,
            rhr_bpm=excluded.rhr_bpm, sleep_minutes=excluded.sleep_minutes, sleep_efficiency=excluded.sleep_efficiency,
            strain=excluded.strain, total_kcal_24h=excluded.total_kcal_24h, raw_payload=excluded.raw_payload,
            updated_at=CAST(unixepoch('subsec')*1000 AS INTEGER)
          RETURNING id, (created_at = updated_at) AS inserted
          """,
          [
            a["source"],
            seid,
            a["local_date"],
            a["recovery_score"],
            a["hrv_rmssd_ms"],
            a["rhr_bpm"],
            a["sleep_minutes"],
            a["sleep_efficiency"],
            a["strain"],
            a["total_kcal_24h"],
            raw(a)
          ]
        )

      unless opts[:suppress_events], do: emit_biometric_recorded(a, result)

      result
    end
  end

  @doc false
  def emit_biometric_recorded(a, result) do
    safe_emit("health.biometric.recorded", %{
      "key" => "#{a["source"]}|#{a["local_date"]}",
      "source" => a["source"],
      "local_date" => a["local_date"],
      "recovery_score" => a["recovery_score"],
      "hrv_rmssd_ms" => a["hrv_rmssd_ms"],
      "rhr_bpm" => a["rhr_bpm"],
      "sleep_minutes" => a["sleep_minutes"],
      "sleep_efficiency" => a["sleep_efficiency"],
      "strain" => a["strain"],
      "operation" => result["operation"]
    })
  end

  def upsert_body_composition(a, opts \\ []) do
    with :ok <- allow_compatibility_write(a, opts) do
      ld = a["local_date"] || local_date(a["measured_at"])

      result =
        upsert_result(
          """
          INSERT INTO body_composition
            (source, source_event_id, measured_at, local_date, weight_kg, body_fat_pct, fat_free_mass_kg, fat_mass_kg, muscle_mass_kg, bone_mass_kg, hydration_kg, raw_payload)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(source, source_event_id) DO UPDATE SET
            measured_at=excluded.measured_at, local_date=excluded.local_date, weight_kg=excluded.weight_kg,
            body_fat_pct=excluded.body_fat_pct, fat_free_mass_kg=excluded.fat_free_mass_kg, fat_mass_kg=excluded.fat_mass_kg,
            muscle_mass_kg=excluded.muscle_mass_kg, bone_mass_kg=excluded.bone_mass_kg, hydration_kg=excluded.hydration_kg,
            raw_payload=excluded.raw_payload, updated_at=CAST(unixepoch('subsec')*1000 AS INTEGER)
          RETURNING id, (created_at = updated_at) AS inserted
          """,
          [
            a["source"],
            a["source_event_id"],
            a["measured_at"],
            ld,
            a["weight_kg"],
            a["body_fat_pct"],
            a["fat_free_mass_kg"],
            a["fat_mass_kg"],
            a["muscle_mass_kg"],
            a["bone_mass_kg"],
            a["hydration_kg"],
            raw(a)
          ]
        )

      unless opts[:suppress_events],
        do: emit_body_measured(Map.put(a, "local_date", ld), result)

      result
    end
  end

  @doc false
  def emit_body_measured(a, result) do
    safe_emit("health.body.measured", %{
      "source" => a["source"],
      "source_event_id" => a["source_event_id"],
      "local_date" => a["local_date"],
      "weight_kg" => a["weight_kg"],
      "body_fat_pct" => a["body_fat_pct"],
      "muscle_mass_kg" => a["muscle_mass_kg"],
      "operation" => result["operation"]
    })
  end

  def upsert_vital_measurement(a, opts \\ []) do
    with :ok <- allow_compatibility_write(a, opts) do
      ld = a["local_date"] || local_date(a["measured_at"])

      upsert_result(
        """
        INSERT INTO vital_measurements
          (source, source_event_id, measured_at, local_date, kind, systolic_mmhg, diastolic_mmhg, pulse_rate_bpm, temperature_c, spo2_pct, heart_rate_bpm, glucose_mg_dl, value, unit, notes, raw_payload)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(source, source_event_id) DO UPDATE SET
          measured_at=excluded.measured_at, local_date=excluded.local_date, kind=excluded.kind,
          systolic_mmhg=excluded.systolic_mmhg, diastolic_mmhg=excluded.diastolic_mmhg, pulse_rate_bpm=excluded.pulse_rate_bpm,
          temperature_c=excluded.temperature_c, spo2_pct=excluded.spo2_pct, heart_rate_bpm=excluded.heart_rate_bpm,
          glucose_mg_dl=excluded.glucose_mg_dl, value=excluded.value, unit=excluded.unit, notes=excluded.notes,
          raw_payload=excluded.raw_payload, updated_at=CAST(unixepoch('subsec')*1000 AS INTEGER)
        RETURNING id, (created_at = updated_at) AS inserted
        """,
        [
          a["source"],
          a["source_event_id"],
          a["measured_at"],
          ld,
          a["kind"],
          a["systolic_mmhg"],
          a["diastolic_mmhg"],
          a["pulse_rate_bpm"],
          a["temperature_c"],
          a["spo2_pct"],
          a["heart_rate_bpm"],
          a["glucose_mg_dl"],
          a["value"],
          a["unit"],
          a["notes"],
          raw(a)
        ]
      )
    end
  end

  @doc "Atomically upsert a panel and REPLACE all its markers."
  def upsert_blood_panel(a) do
    markers = a["markers"] || []

    {:ok, result} =
      Repo.transaction(fn ->
        %{rows: [[panel_id, inserted]]} =
          Repo.query!(
            """
            INSERT INTO blood_panels (source, source_event_id, sampled_at, lab, panel_name, notes, raw_payload)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source, source_event_id) DO UPDATE SET
              sampled_at=excluded.sampled_at, lab=excluded.lab, panel_name=excluded.panel_name,
              notes=excluded.notes, raw_payload=excluded.raw_payload, updated_at=CAST(unixepoch('subsec')*1000 AS INTEGER)
            RETURNING id, (created_at = updated_at) AS inserted
            """,
            [
              a["source"],
              a["source_event_id"],
              a["sampled_at"],
              a["lab"],
              a["panel_name"],
              a["notes"],
              raw(a)
            ]
          )

        Repo.query!("DELETE FROM blood_markers WHERE panel_id = ?", [panel_id])

        flagged =
          Enum.reduce(markers, [], fn m, acc ->
            Repo.query!(
              """
              INSERT INTO blood_markers (panel_id, marker, value, value_text, comparator, unit, reference_low, reference_high, optimal_low, optimal_high, flag)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              """,
              [
                panel_id,
                m["marker"],
                m["value"],
                m["value_text"],
                m["comparator"],
                m["unit"],
                m["reference_low"],
                m["reference_high"],
                m["optimal_low"],
                m["optimal_high"],
                m["flag"]
              ]
            )

            if m["flag"] && m["flag"] != "normal", do: [m["marker"] | acc], else: acc
          end)

        %{
          "panel_id" => panel_id,
          "operation" => op(inserted),
          "markers_count" => length(markers),
          "flagged" => Enum.reverse(flagged)
        }
      end)

    safe_emit("health.blood_panel.recorded", %{
      "panel_id" => result["panel_id"],
      "source" => a["source"],
      "source_event_id" => a["source_event_id"],
      "sampled_at" => a["sampled_at"],
      "lab" => a["lab"],
      "panel_name" => a["panel_name"],
      "markers_count" => result["markers_count"],
      "flagged_count" => length(result["flagged"]),
      "operation" => result["operation"]
    })

    result
  end

  # ── reads ───────────────────────────────────────────────────────────────────

  def daily_summary(date \\ nil) do
    target = date || today_local()

    events =
      query_maps(
        "SELECT activity_kind, active_kcal, started_at, ended_at, source FROM activity_events WHERE local_date = ?",
        [target]
      )

    {by_kind, sources, kcal_total} =
      Enum.reduce(events, {%{}, MapSet.new(), 0}, fn ev, {bk, ss, tot} ->
        mins = minutes_between(ev["started_at"], ev["ended_at"])
        kcal = ev["active_kcal"] || 0
        slot = Map.get(bk, ev["activity_kind"], %{"minutes" => 0.0, "active_kcal" => 0})

        slot = %{
          "minutes" => slot["minutes"] + max(0.0, mins),
          "active_kcal" => slot["active_kcal"] + kcal
        }

        {Map.put(bk, ev["activity_kind"], slot), MapSet.put(ss, ev["source"]), tot + kcal}
      end)

    rounded =
      Map.new(by_kind, fn {k, v} ->
        {k, %{"minutes" => round(v["minutes"]), "active_kcal" => round(v["active_kcal"])}}
      end)

    biometric =
      query_maps(
        "SELECT source, recovery_score, hrv_rmssd_ms, rhr_bpm, sleep_minutes, sleep_efficiency, strain, total_kcal_24h FROM biometric_daily WHERE local_date = ? ORDER BY updated_at DESC LIMIT 1",
        [target]
      )
      |> List.first()

    missing =
      if(events == [], do: ["activity"], else: []) ++
        if is_nil(biometric), do: ["biometric"], else: []

    %{
      "date" => target,
      "activity" => %{
        "active_kcal_total" => round(kcal_total),
        "by_kind" => rounded,
        "event_count" => length(events),
        "sources" => MapSet.to_list(sources)
      },
      "biometric" => biometric,
      "symptoms" => symptom_summary(target),
      "missing" => missing
    }
  end

  def get_activity_events(p) do
    {from, to} = date_range(p)

    {filt, params} =
      build_filters([
        {"local_date BETWEEN ? AND ?", [from, to]},
        eq("activity_kind", p["kind"]),
        eq("source", p["source"])
      ])

    query_maps(
      "SELECT * FROM activity_events WHERE #{filt} ORDER BY started_at DESC LIMIT ?",
      params ++ [limit(p)]
    )
  end

  def get_biometric_daily(p) do
    {from, to} = date_range(p)

    {filt, params} =
      build_filters([{"local_date BETWEEN ? AND ?", [from, to]}, eq("source", p["source"])])

    query_maps(
      "SELECT * FROM biometric_daily WHERE #{filt} ORDER BY local_date DESC LIMIT ?",
      params ++ [limit(p)]
    )
  end

  def get_body_composition(%{"latest" => true} = p) do
    {filt, params} = build_filters([eq("source", p["source"])])
    where = if filt == "1", do: "", else: "WHERE #{filt}"

    query_maps(
      "SELECT * FROM body_composition #{where} ORDER BY measured_at DESC LIMIT 1",
      params
    )
  end

  def get_body_composition(p) do
    {filt, params} =
      build_filters([range("local_date", p["from"], p["to"]), eq("source", p["source"])])

    where = if filt == "1", do: "", else: "WHERE #{filt}"

    query_maps(
      "SELECT * FROM body_composition #{where} ORDER BY measured_at DESC LIMIT ?",
      params ++ [limit(p)]
    )
  end

  def get_vital_measurements(p) do
    {filt, params} =
      build_filters([
        range("local_date", p["from"], p["to"]),
        eq("kind", p["kind"]),
        eq("source", p["source"])
      ])

    where = if filt == "1", do: "", else: "WHERE #{filt}"

    query_maps(
      "SELECT * FROM vital_measurements #{where} ORDER BY measured_at DESC LIMIT ?",
      params ++ [limit(p)]
    )
  end

  def get_blood_panels(p) do
    {filt, params} =
      build_filters([
        datetime_range("sampled_at", p["from"], p["to"]),
        eq("source", p["source"])
      ])

    where = if filt == "1", do: "", else: "WHERE #{filt}"

    panels =
      query_maps(
        "SELECT * FROM blood_panels #{where} ORDER BY julianday(sampled_at) DESC, id DESC LIMIT ?",
        params ++ [limit(p, 100, 500)]
      )

    if p["with_markers"] do
      Enum.map(panels, fn panel ->
        markers =
          query_maps("SELECT * FROM blood_markers WHERE panel_id = ? ORDER BY marker", [
            panel["id"]
          ])

        Map.put(panel, "markers", markers)
      end)
    else
      panels
    end
  end

  def get_blood_markers(p) do
    order =
      if p["marker"],
        do: "ORDER BY julianday(bp.sampled_at) ASC, bm.id ASC",
        else: "ORDER BY julianday(bp.sampled_at) DESC, bm.marker ASC"

    {filt, params} =
      build_filters([
        eq("bm.marker", p["marker"]),
        gte_datetime("bp.sampled_at", p["from"]),
        lte_datetime("bp.sampled_at", p["to"])
      ])

    where = if filt == "1", do: "", else: "WHERE #{filt}"

    query_maps(
      "SELECT bm.*, bp.sampled_at, bp.lab, bp.panel_name, bp.source AS panel_source FROM blood_markers bm JOIN blood_panels bp ON bp.id = bm.panel_id #{where} #{order} LIMIT ?",
      params ++ [limit(p)]
    )
  end

  def list_markers,
    do:
      query_maps(
        "SELECT marker, COUNT(*) AS count FROM blood_markers GROUP BY marker ORDER BY count DESC, marker ASC",
        []
      )

  def list_sources do
    %{
      "counts" => %{
        "activity_events" =>
          query_maps("SELECT source, COUNT(*) AS count FROM activity_events GROUP BY source", []),
        "biometric_daily" =>
          query_maps("SELECT source, COUNT(*) AS count FROM biometric_daily GROUP BY source", []),
        "symptom_observations" =>
          query_maps(
            "SELECT source, COUNT(*) AS count FROM symptom_observations GROUP BY source",
            []
          )
      }
    }
  end

  def health_check do
    %{rows: [[n]]} = Repo.query!("SELECT COUNT(*) FROM sqlite_master WHERE type='table'", [])
    %{"status" => "ok", "tables" => n, "local_tz" => tz()}
  end

  # ── deletes (dry-run/confirm) ────────────────────────────────────────────────

  def delete_activity(id, confirm), do: delete_row("activity_events", id, confirm)
  def delete_biometric_daily(id, confirm), do: delete_row("biometric_daily", id, confirm)
  def delete_body_composition(id, confirm), do: delete_row("body_composition", id, confirm)
  def delete_vital_measurement(id, confirm), do: delete_row("vital_measurements", id, confirm)

  def delete_blood_panel(id, confirm) do
    case query_maps("SELECT * FROM blood_panels WHERE id = ?", [id]) do
      [] ->
        {:error, :not_found}

      [row] ->
        %{rows: [[mc]]} =
          Repo.query!("SELECT COUNT(*) FROM blood_markers WHERE panel_id = ?", [id])

        if confirm do
          Repo.query!("DELETE FROM blood_panels WHERE id = ?", [id])
          {:ok, %{"deleted" => true, "row" => row, "markers_deleted" => mc}}
        else
          {:ok, %{"dry_run" => true, "row" => row, "markers_count" => mc}}
        end
    end
  end

  # ── regimen (medications / supplements) ──────────────────────────────────────

  @regimen_kinds ~w(medication supplement)
  @regimen_fields ~w(name dose dose_unit form schedule reason started_on ended_on notes)

  def regimen_kinds, do: @regimen_kinds

  @doc """
  Insert one regimen episode. The name is the identity key across episodes, so
  two guards keep it honest without ever auto-merging variants:

  - an ACTIVE item with the same normalized name (case/spacing/punctuation
    folded) is rejected as `{:error, {:duplicate_active, row}}` unless
    `allow_duplicate` — restarting an ENDED episode with the exact name stays
    allowed (that is the episode convention);
  - genuinely distinct variants ("Magnesium Citrate" vs "Magnesiumglycinat")
    are inserted as separate rows, with near-matches returned under "similar"
    so the caller can keep names consistent instead of fragmenting history.

  When the internal LLM gateway is configured the stored name is first
  normalized (`Mcp.Health.RegimenNormalize`): a brand alias / respelling of an
  existing item adopts that item's exact name (so the guards above fire
  naturally and episodes chain), otherwise the cleaned canonical is stored and
  the given spelling is echoed back under "given". Advisory only — gateway
  failure falls back to the given name.
  """
  def add_regimen_item(kind, p) when kind in @regimen_kinds do
    given = String.trim(p["name"] || "")

    existing =
      query_maps("SELECT id, name, started_on, ended_on FROM regimen_items WHERE kind = ?", [
        kind
      ])

    name = resolve_regimen_name(kind, given, existing, p)
    norm = norm_key(name)
    dup = Enum.find(existing, &(is_nil(&1["ended_on"]) and norm_key(&1["name"]) == norm))

    if dup != nil and !p["allow_duplicate"] do
      {:error, {:duplicate_active, dup}}
    else
      similar =
        existing
        |> Enum.reject(&(norm_key(&1["name"]) == norm))
        |> Enum.filter(&similar_names?(name, &1["name"]))
        |> Enum.map(&Map.put(&1, "active", is_nil(&1["ended_on"])))

      %{rows: [[id]]} =
        Repo.query!(
          """
          INSERT INTO regimen_items (kind, name, dose, dose_unit, form, schedule, reason, started_on, ended_on, notes)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          RETURNING id
          """,
          [
            kind,
            name,
            p["dose"],
            p["dose_unit"],
            p["form"],
            p["schedule"],
            p["reason"],
            p["started_on"] || today_local(),
            nilify(p["ended_on"]),
            p["notes"]
          ]
        )

      base = %{"id" => id, "operation" => "inserted", "name" => name}
      base = if name != given, do: Map.put(base, "given", given), else: base
      if similar == [], do: base, else: Map.put(base, "similar", similar)
    end
  end

  def list_regimen_items(kind, p) when kind in @regimen_kinds do
    active = if p["include_ended"], do: nil, else: {"ended_on IS NULL", []}
    {filt, params} = build_filters([eq("kind", kind), active])

    query_maps(
      """
      SELECT * FROM regimen_items WHERE #{filt}
      ORDER BY (ended_on IS NOT NULL), name COLLATE NOCASE LIMIT ?
      """,
      params ++ [limit(p)]
    )
  end

  @doc """
  Partial update of one regimen row (kind-pinned so a medication tool can't touch
  a supplement row and vice versa). Only the fields present in `p` are written;
  an empty string clears a field back to NULL (e.g. ended_on:"" reactivates).
  """
  def update_regimen_item(id, kind, p) when kind in @regimen_kinds do
    updates = for f <- @regimen_fields, Map.has_key?(p, f), do: {f, nilify(p[f])}

    cond do
      updates == [] ->
        {:error, :no_fields}

      query_maps("SELECT id FROM regimen_items WHERE id = ? AND kind = ?", [id, kind]) == [] ->
        {:error, :not_found}

      true ->
        set = Enum.map_join(updates, ", ", fn {f, _} -> "#{f} = ?" end)

        Repo.query!(
          "UPDATE regimen_items SET #{set}, updated_at = CAST(unixepoch('subsec')*1000 AS INTEGER) WHERE id = ?",
          Enum.map(updates, &elem(&1, 1)) ++ [id]
        )

        [row] = query_maps("SELECT * FROM regimen_items WHERE id = ?", [id])
        {:ok, row}
    end
  end

  def delete_regimen_item(id, kind, confirm) when kind in @regimen_kinds do
    case query_maps("SELECT * FROM regimen_items WHERE id = ? AND kind = ?", [id, kind]) do
      [] ->
        {:error, :not_found}

      [row] ->
        if confirm do
          Repo.query!("DELETE FROM regimen_items WHERE id = ?", [id])
          {:ok, %{"deleted" => true, "row" => row}}
        else
          {:ok, %{"dry_run" => true, "row" => row}}
        end
    end
  end

  defp nilify(""), do: nil
  defp nilify(v), do: v

  # Name identity/similarity. norm_key folds case, spacing, and punctuation so
  # "magnesium-glycinate" == "Magnesium Glycinate" (the dedup key); similarity
  # is token overlap plus substring containment for tokens >= 5 chars, so the
  # German compound "Magnesiumglycinat" still matches "Magnesium Citrate" as a
  # near-miss without the two ever being treated as the same item.
  @regimen_stop_tokens ~w(mg ug mcg iu ie ml drops tropfen kapsel kapseln capsule capsules tablet tablets tabletten)

  defp norm_key(name), do: name |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}]+/u, "")

  defp regimen_tokens(name) do
    name
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.reject(&(&1 in @regimen_stop_tokens or Regex.match?(~r/^\d+$/, &1)))
  end

  defp similar_names?(a, b) do
    tb = regimen_tokens(b)

    Enum.any?(regimen_tokens(a), fn x ->
      Enum.any?(tb, fn y ->
        x == y or
          (String.length(x) >= 5 and String.length(y) >= 5 and
             (String.contains?(x, y) or String.contains?(y, x)))
      end)
    end)
  end

  # LLM name hygiene (advisory; see Mcp.Health.RegimenNormalize). same_as an
  # existing item adopts that row's exact name — the active-dup guard and
  # episode chaining then follow deterministically; otherwise the cleaned
  # canonical is stored. :skip (unconfigured / error / low confidence) keeps
  # the given name; a write is never blocked by the gateway.
  defp resolve_regimen_name(kind, given, existing, p) do
    hints = %{"dose" => p["dose"], "dose_unit" => p["dose_unit"], "form" => p["form"]}
    names = Enum.map(existing, & &1["name"])

    case Mcp.Health.RegimenNormalize.normalize(kind, given, names, hints) do
      {:ok, %{same_as: same}} when is_binary(same) -> same
      {:ok, %{canonical: c}} when is_binary(c) and c != "" -> c
      _ -> given
    end
  end

  # ── lean view shaping (strip raw/bookkeeping, drop nulls, project fields) ─────

  def shape_list(rows, opts \\ %{}) do
    key = Map.get(opts, :key, "rows")
    include_raw = Map.get(opts, :include_raw, false)
    drop_nulls = Map.get(opts, :drop_nulls, true)
    fields = Map.get(opts, :fields)

    meta =
      if include_raw, do: ~w(created_at updated_at), else: ~w(created_at updated_at raw_payload)

    shaped =
      Enum.map(rows, fn r ->
        r
        |> Map.drop(meta)
        |> maybe_project(fields)
        |> maybe_drop_nulls(drop_nulls)
      end)

    %{"count" => length(rows), key => shaped}
  end

  defp maybe_project(m, nil), do: m
  defp maybe_project(m, fields), do: Map.take(m, Enum.uniq(["id" | fields]))
  defp maybe_drop_nulls(m, false), do: m
  defp maybe_drop_nulls(m, true), do: :maps.filter(fn _k, v -> v != nil end, m)

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp upsert_result(sql, params) do
    %{rows: [[id, inserted]]} = Repo.query!(sql, params)
    %{"id" => id, "operation" => op(inserted)}
  end

  # A health write must never fail because of the triggers context (which
  # itself rescues); belt and suspenders.
  defp safe_emit(topic, payload) do
    Mcp.Triggers.emit(topic, payload)
    :ok
  rescue
    _ -> :ok
  end

  defp op(1), do: "inserted"
  defp op(_), do: "updated"

  defp raw(%{"raw_payload" => rp}) when not is_nil(rp), do: Jason.encode!(rp)
  defp raw(_), do: nil

  defp delete_row(table, id, confirm) do
    case query_maps("SELECT * FROM #{table} WHERE id = ?", [id]) do
      [] ->
        {:error, :not_found}

      [row] ->
        cond do
          not confirm ->
            {:ok, %{"dry_run" => true, "row" => row}}

          provider_managed_source?(row["source"]) ->
            {:error, :provider_managed_source}

          true ->
            Repo.query!("DELETE FROM #{table} WHERE id = ?", [id])
            {:ok, %{"deleted" => true, "row" => row}}
        end
    end
  end

  defp allow_compatibility_write(attrs, opts) do
    if provider_managed_source?(attrs["source"]) and opts[:provider_compatibility] != true,
      do: {:error, :provider_managed_source},
      else: :ok
  end

  defp validate_biometric_source(source) do
    if valid_biometric_source?(source), do: :ok, else: {:error, :invalid_biometric_source}
  end

  defp query_maps(sql, params) do
    %{columns: cols, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end

  defp minutes_between(start_iso, end_iso) do
    with {:ok, s, _} <- DateTime.from_iso8601(start_iso),
         {:ok, e, _} <- DateTime.from_iso8601(end_iso) do
      DateTime.diff(e, s, :millisecond) / 60_000
    else
      _ -> 0.0
    end
  end

  defp limit(p, default \\ 200, max \\ 1000) do
    case p["limit"] do
      n when is_integer(n) and n > 0 -> min(n, max)
      _ -> default
    end
  end

  defp date_range(p) do
    today = today_local()
    {p["from"] || today, p["to"] || today}
  end

  # filter builders: each returns {sql_fragment | nil, params}
  defp eq(_col, nil), do: nil
  defp eq(col, val), do: {"#{col} = ?", [val]}

  defp range(_col, nil, nil), do: nil
  defp range(col, from, nil), do: {"#{col} >= ?", [from]}
  defp range(col, nil, to), do: {"#{col} <= ?", [to]}
  defp range(col, from, to), do: {"#{col} BETWEEN ? AND ?", [from, to]}

  defp gte_datetime(_col, nil), do: nil
  defp gte_datetime(col, value), do: {"julianday(#{col}) >= julianday(?)", [value]}
  defp lte_datetime(_col, nil), do: nil
  defp lte_datetime(col, value), do: {"julianday(#{col}) <= julianday(?)", [value]}

  defp datetime_range(_col, nil, nil), do: nil

  defp datetime_range(col, from, nil),
    do: {"julianday(#{col}) >= julianday(?)", [from]}

  defp datetime_range(col, nil, to),
    do: {"julianday(#{col}) <= julianday(?)", [to]}

  defp datetime_range(col, from, to),
    do: {"julianday(#{col}) BETWEEN julianday(?) AND julianday(?)", [from, to]}

  defp build_filters(clauses) do
    present = Enum.reject(clauses, &is_nil/1)

    case present do
      [] ->
        {"1", []}

      _ ->
        {present |> Enum.map(&elem(&1, 0)) |> Enum.join(" AND "),
         Enum.flat_map(present, &elem(&1, 1))}
    end
  end
end
