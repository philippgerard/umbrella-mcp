defmodule Mcp.Food do
  @moduledoc """
  Food context (ported from the earlier TypeScript server). Reads over the
  adopted foodlog.db — day summaries (stored per-entry rollups summed by
  local_date), entries + items, goals, weight history, profile — plus the
  capture entry points (photo/text `log_food`, barcode, lookup, water, weight,
  goals). The capture pipeline itself (LLM identification, USDA/OFF lookup, the
  image pipeline + S3) lives in the `Mcp.Food.*` modules.
  """
  import Ecto.Query
  alias Mcp.Repos.Food, as: Repo

  alias Mcp.Food.{
    Entry,
    Goal,
    Item,
    NutrientBounds,
    Profile,
    StatedNutrientProvenance,
    Weight
  }

  @macro_fields ~w(kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml caffeine_mg alcohol_g)a
  @analysis_queued "analysis queued"
  @analysis_queue_failed "analysis queue unavailable; repeat the same request to retry"

  def today_local_date do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    case DateTime.now(tz) do
      {:ok, dt} -> dt |> DateTime.to_date() |> Date.to_iso8601()
      _ -> Date.utc_today() |> Date.to_iso8601()
    end
  end

  @doc "Local food-photo footprint for the operational Console overview."
  @spec storage_stats() :: %{files: non_neg_integer(), bytes: non_neg_integer()}
  def storage_stats do
    from(e in Entry,
      where: e.image_storage == "local",
      select: %{
        files: count(e.id),
        bytes: coalesce(sum(e.image_bytes), 0)
      }
    )
    |> Repo.one()
  end

  # ── day summary ───────────────────────────────────────────────────────────────

  @doc "Totals for a local date (default today) + the active goal + remaining."
  def day_summary(date \\ nil) do
    date = date || today_local_date()

    totals =
      from(e in Entry,
        where: e.local_date == ^date,
        select: %{
          kcal: coalesce(sum(e.total_kcal), 0.0),
          protein_g: coalesce(sum(e.total_protein_g), 0.0),
          carbs_g: coalesce(sum(e.total_carbs_g), 0.0),
          fat_g: coalesce(sum(e.total_fat_g), 0.0),
          sugar_g: coalesce(sum(e.total_sugar_g), 0.0),
          fiber_g: coalesce(sum(e.total_fiber_g), 0.0),
          sodium_mg: coalesce(sum(e.total_sodium_mg), 0.0),
          water_ml: coalesce(sum(e.total_water_ml), 0.0),
          caffeine_mg: coalesce(sum(e.total_caffeine_mg), 0.0),
          alcohol_g: coalesce(sum(e.total_alcohol_g), 0.0)
        }
      )
      |> Repo.one()

    counts =
      from(e in Entry,
        where: e.local_date == ^date,
        select: %{
          entries: count(e.id),
          open: filter(count(e.id), e.status != "analyzed")
        }
      )
      |> Repo.one()

    goal = active_goal(date)

    %{
      "date" => date,
      "entries" => counts.entries,
      "open_entries" => counts.open,
      "totals" => round_macros(totals),
      "goals" => goal && shape_goal(goal),
      "remaining" => remaining(totals, goal)
    }
    |> merge_activity_adjustment(activity_adjustment(date), goal, totals)
    |> drop_nil()
  end

  # Workout eat-back (`Mcp.Food.ActivityAdjustment`): an in-process read of
  # the health context's day, DEFENSIVE like every cross-context read — a
  # failing health source must never break a food response (it degrades to an
  # `activity_adjustment_unavailable` marker). `:food_activity_source` is the
  # seam: `:disabled` (the test default) skips the whole block so hermetic
  # food tests keep their exact shapes; a 1-arity fun replaces the health read.
  defp activity_adjustment(date) do
    case Application.get_env(:mcp, :food_activity_source, &Mcp.Health.daily_summary/1) do
      :disabled ->
        :skip

      fetch when is_function(fetch, 1) ->
        by_kind = get_in(fetch.(date), ["activity", "by_kind"]) || %{}
        {:ok, Mcp.Food.ActivityAdjustment.compute(by_kind)}
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp merge_activity_adjustment(summary, :skip, _goal, _totals), do: summary

  defp merge_activity_adjustment(summary, :unavailable, _goal, _totals),
    do: Map.put(summary, "activity_adjustment_unavailable", true)

  defp merge_activity_adjustment(summary, {:ok, adj}, goal, totals) do
    summary = Map.put(summary, "activity_adjustment", adj)

    # Adjusted views only when something was actually earned AND a goal
    # exists to adjust — the base "goals"/"remaining" stay untouched.
    if adj["source"] == "workouts" and goal != nil do
      summary
      |> Map.put("adjusted_goals", adjusted_goals(goal, adj))
      |> Map.put("adjusted_remaining", adjusted_remaining(totals, goal, adj))
    else
      summary
    end
  end

  defp adjusted_goals(%Goal{} = g, adj) do
    shape_goal(g)
    |> bump("daily_kcal", adj["kcal"])
    |> bump("daily_protein_g", adj["protein_g"])
    |> bump("daily_carbs_g", adj["carbs_g"])
  end

  # Only a goal field that exists can be bumped — a bonus without a base
  # target stays visible in activity_adjustment itself.
  defp bump(map, key, add) do
    case Map.get(map, key) do
      base when is_number(base) -> Map.put(map, key, base + add)
      _ -> map
    end
  end

  defp adjusted_remaining(totals, %Goal{} = g, adj) do
    %{
      "kcal" => sub(add_bonus(g.daily_kcal, adj["kcal"]), totals.kcal),
      "protein_g" => sub(add_bonus(g.daily_protein_g, adj["protein_g"]), totals.protein_g),
      "carbs_g" => sub(add_bonus(g.daily_carbs_g, adj["carbs_g"]), totals.carbs_g),
      "fat_g" => sub(g.daily_fat_g, totals.fat_g)
    }
    |> drop_nil()
  end

  defp add_bonus(nil, _add), do: nil
  defp add_bonus(base, add), do: base + add

  # ── capture preview (food:read — runs the pipeline, stores nothing) ────────

  @doc """
  Preview the analysis pipeline for a text description: identify → price via
  OFF/USDA/CIQUAL (or LLM fallback) → per-item per-100g + consumed totals.
  Stores nothing. Returns the pipeline result map (status/items/status_reason);
  each item is enriched with a `consumed` block (solid-food moisture is not
  counted as hydration — water_ml is nulled for non-liquids).
  """
  def lookup_food(args) when is_map(args) do
    case resolve_image(args) do
      {:error, msg} ->
        {:error, msg}

      {:ok, norm} ->
        input = %{description: args["description"]}
        input = if norm, do: Map.put(input, :image_bytes, norm.bytes), else: input
        result = Mcp.Food.Pipeline.run(input)

        items =
          (result["items"] || [])
          |> Enum.map(fn it ->
            nutrients = it["nutrients_per_100g"] || %{}

            authoritative =
              nutrients
              |> Map.merge(Mcp.Food.Lookup.consumed_from_per_100g(nutrients, it["portion_g"]))
              |> Map.merge(%{
                "portion_g" => it["portion_g"],
                "identity_kind" => it["identity_kind"]
              })
              |> StatedNutrientProvenance.apply_to_row(it["stated_nutrient_provenance"])

            nutrients =
              Map.take(
                authoritative,
                ~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g alcohol_per_100g)
              )

            consumed =
              Map.take(
                authoritative,
                ~w(kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml caffeine_mg alcohol_g)
              )

            consumed =
              if it["identity_kind"] != "liquid",
                do: Map.put(consumed, "water_ml", nil),
                else: consumed

            it
            |> Map.put("nutrients_per_100g", nutrients)
            |> Map.put("consumed", consumed)
          end)

        {:ok, Map.put(result, "items", items)}
    end
  end

  # Resolve an optional photo from image_base64 (+ image_mime) or image_url,
  # validating + re-encoding it to clean JPEG. Returns {:ok, normalized | nil} or
  # {:error, message}. nil = no image supplied (the text path).
  defp resolve_image(args) do
    cond do
      b64 = args["image_base64"] -> resolve_b64(b64, args["image_mime"])
      url = args["image_url"] -> resolve_url(url)
      true -> {:ok, nil}
    end
  end

  defp resolve_b64(_b64, nil),
    do: {:error, "image_mime is required when image_base64 is provided"}

  defp resolve_b64(b64, mime) do
    case Base.decode64(b64) do
      {:ok, bytes} -> normalize_or_error(bytes, mime)
      :error -> {:error, "image_base64 is not valid base64"}
    end
  end

  defp resolve_url(url) do
    case Mcp.Food.Image.fetch_remote_image_bytes(url) do
      {:ok, %{bytes: bytes, mime: mime}} -> normalize_or_error(bytes, mime)
      {:error, msg} -> {:error, "image_url: #{msg}"}
    end
  end

  defp normalize_or_error(bytes, mime) do
    case Mcp.Food.Image.normalize(bytes, mime) do
      {:ok, norm} -> {:ok, norm}
      {:error, %{message: m}} -> {:error, "image rejected: #{m}"}
    end
  end

  # ── capture persist (food:write — log a meal via the pipeline) ─────────────

  @meal_types ~w(breakfast lunch dinner snack)

  # A few obvious client synonyms → the canonical set. Anything not covered here
  # (and not already canonical) becomes nil.
  @meal_type_synonyms %{
    "brunch" => "breakfast",
    "morning" => "breakfast",
    "supper" => "dinner",
    "tea" => "dinner",
    "dessert" => "snack",
    "morning snack" => "snack",
    "afternoon snack" => "snack",
    "evening snack" => "snack",
    "midnight snack" => "snack",
    "late night snack" => "snack"
  }

  @doc """
  Coerce a client-supplied `meal_type` down to the DB's allowed set
  (`breakfast|lunch|dinner|snack`) or `nil`. Case/whitespace are normalized and a
  few obvious synonyms map through; anything unrecognized (a blank string, a typo,
  a whole phrase) becomes `nil`. Without this, an off-list value trips the
  `meal_type` CHECK constraint and `Repo.insert!` raises `Ecto.ConstraintError`,
  crashing the whole log call — a failure seen when an agent logged food from text.
  """
  def normalize_meal_type(nil), do: nil

  def normalize_meal_type(v) when is_binary(v) do
    key = v |> String.trim() |> String.downcase()
    if key in @meal_types, do: key, else: Map.get(@meal_type_synonyms, key)
  end

  def normalize_meal_type(_), do: nil

  @doc """
  Log a meal from text and/or a photo. Neither modality analyses inline: the
  entry is reserved first and returns a durable queued receipt, and an Oban
  worker runs the identify → price pipeline and updates the same entry
  afterward.

  Text used to run the pipeline synchronously. It could not: a multi-item
  description costs one identify LLM call plus a per-item OFF/USDA/CIQUAL probe
  plus a macro-fallback LLM call per unresolved item, which routinely outran the
  MCP transport's request deadline. The caller then saw a transport error for a
  write that had in fact succeeded and retried it into a duplicate — with
  *different* macros, because the pipeline is non-deterministic.

  `client_request_id` is an idempotency key. Pass the same explicit value after a
  retry or timeout to return the existing entry without another paid analysis.
  Pass distinct explicit ids when the same meal should intentionally be logged
  more than once.
  """
  def log_food(args) do
    crid = effective_client_request_id(args)
    args = if crid, do: Map.put(args, "client_request_id", crid), else: args
    desc = args["description"]
    existing = crid && entry_by_crid(crid)
    has_text = is_binary(desc) and String.trim(desc) != ""

    cond do
      existing ->
        maybe_requeue_analysis(existing)
        {:ok, respond(existing.id, existing.local_date, args)}

      true ->
        case resolve_image(args) do
          {:error, msg} ->
            {:error, msg}

          {:ok, nil} when not has_text ->
            {:error,
             "a description or an image (image_base64 + image_mime, or image_url) is required."}

          {:ok, norm} ->
            do_log_food(args, desc, norm)
        end
    end
  end

  @doc """
  Log a photo that has already passed `Mcp.Food.Image.normalize/2` and been stored
  by the trusted HTTP intake. This avoids decoding and recompressing the same JPEG.
  """
  def log_uploaded_photo(
        %{
          sha256: sha256,
          rel_path: rel_path,
          mime: mime,
          bytes: bytes
        } = saved
      )
      when is_binary(sha256) and is_binary(rel_path) and is_binary(mime) and
             is_integer(bytes) do
    args = %{
      "client_request_id" => photo_client_request_id(sha256),
      "minimal_response" => true
    }

    do_log_saved_food(args, nil, saved)
  end

  defp do_log_food(args, desc, norm) do
    saved = norm && Mcp.Food.Image.save_image(norm.bytes, norm.mime)

    do_log_saved_food(args, desc, saved)
  end

  defp do_log_saved_food(args, desc, saved) do
    eaten = args["eaten_at"] || now_ms()
    date = local_date_of(eaten)

    attrs = %{
      client_request_id: args["client_request_id"],
      logged_at: now_ms(),
      eaten_at: eaten,
      local_date: date,
      input_modality: if(saved, do: "image", else: "text"),
      raw_input: desc,
      meal_type: normalize_meal_type(args["meal_type"]),
      status: "unanalyzed",
      status_reason: @analysis_queued,
      notes: args["notes"],
      image_local_path: saved && saved.rel_path,
      image_mime: saved && saved.mime,
      image_bytes: saved && saved.bytes,
      image_sha256: saved && saved.sha256,
      image_storage: saved && "local"
    }

    case reserve_entry(attrs) do
      {:ok, {:existing, %Entry{} = entry}} ->
        maybe_requeue_analysis(entry)
        {:ok, respond(entry.id, entry.local_date, args)}

      {:ok, {:inserted, %Entry{} = entry}} ->
        enqueue_analysis(entry.id)
        {:ok, respond(entry.id, entry.local_date, args)}

      {:error, _reason} ->
        {:error, "could not persist the food entry"}
    end
  end

  defp reserve_entry(attrs) do
    Repo.transaction(
      fn ->
        case attrs.client_request_id && entry_by_crid(attrs.client_request_id) do
          %Entry{} = existing ->
            {:existing, existing}

          _ ->
            case Repo.insert(Ecto.Changeset.change(%Entry{}, attrs)) do
              {:ok, entry} -> {:inserted, entry}
              {:error, changeset} -> Repo.rollback(changeset)
            end
        end
      end,
      mode: :immediate
    )
  end

  # An idempotent repeat (same client_request_id) must not strand an entry whose
  # job never landed — re-enqueue when the row is still waiting, and resurrect
  # one whose enqueue itself failed. An entry already running or already
  # finalized is left alone.
  defp maybe_requeue_analysis(%Entry{input_modality: modality} = entry)
       when modality in ["image", "text"] do
    cond do
      entry.status == "failed" and entry.status_reason == @analysis_queue_failed ->
        mark_analysis_queued(entry.id)
        enqueue_analysis(entry.id)

      entry.status == "unanalyzed" and analysis_waiting_for_job?(entry.status_reason) ->
        enqueue_analysis(entry.id)

      true ->
        :ok
    end
  end

  defp maybe_requeue_analysis(_entry), do: :ok

  defp analysis_waiting_for_job?(reason) do
    not (is_binary(reason) and
           (String.starts_with?(reason, "analysis running") or
              String.starts_with?(reason, "analysis retry scheduled")))
  end

  defp enqueue_analysis(entry_id) do
    enqueue =
      Application.get_env(:mcp, :food_analysis_enqueue, &default_analysis_enqueue/1)

    case enqueue.(entry_id) do
      {:ok, _job} ->
        :ok

      :ok ->
        :ok

      {:error, reason} ->
        mark_analysis_queue_failed(entry_id, reason)

      other ->
        mark_analysis_queue_failed(entry_id, other)
    end
  rescue
    exception -> mark_analysis_queue_failed(entry_id, exception)
  end

  defp default_analysis_enqueue(entry_id) do
    %{entry_id: entry_id}
    |> Mcp.Food.LogFoodWorker.new()
    |> Oban.insert()
  end

  defp mark_analysis_queued(entry_id) do
    from(e in Entry, where: e.id == ^entry_id)
    |> Repo.update_all(set: [status: "unanalyzed", status_reason: @analysis_queued])

    :ok
  end

  defp mark_analysis_queue_failed(entry_id, reason) do
    from(e in Entry, where: e.id == ^entry_id)
    |> Repo.update_all(set: [status: "failed", status_reason: @analysis_queue_failed])

    Mcp.Food.LogFoodWorker.record_enqueue_failure(entry_id, reason)
    :ok
  end

  defp effective_client_request_id(args) do
    case args["client_request_id"] do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  # Keep the historical "image-ref:" prefix: it is already persisted as the
  # SHA-based idempotency identity for direct /food-photo entries.
  defp photo_client_request_id(sha256), do: "image-ref:#{sha256}"

  @doc "Log a meal from a barcode (OFF → USDA branded). Returns `{:ok, response}`."
  def log_barcode(args) do
    crid = args["client_request_id"]
    existing = crid && entry_by_crid(crid)

    cond do
      existing ->
        {:ok, respond(existing.id, existing.local_date, args)}

      not valid_optional_barcode_portion?(args["grams_consumed"]) ->
        {:error, "Invalid barcode portion; grams_consumed must be within supported bounds"}

      true ->
        eaten = args["eaten_at"] || now_ms()
        date = local_date_of(eaten)

        entry =
          Repo.insert!(%Entry{
            client_request_id: crid,
            logged_at: now_ms(),
            eaten_at: eaten,
            local_date: date,
            input_modality: "barcode",
            raw_input: args["barcode"],
            meal_type: normalize_meal_type(args["meal_type"]),
            status: "unanalyzed"
          })

        pipeline =
          Mcp.Food.Pipeline.barcode_pipeline(
            args["barcode"],
            args["grams_consumed"],
            args["portion_desc"]
          )

        finalize_entry(entry.id, pipeline)
        {:ok, respond(entry.id, date, args)}
    end
  end

  defp valid_optional_barcode_portion?(nil), do: true
  defp valid_optional_barcode_portion?(value), do: NutrientBounds.valid_portion?(value)

  @doc false
  def finalize_entry(entry_id, pipeline) do
    result =
      Repo.transaction(
        fn ->
          entry = Repo.get(Entry, entry_id) || Repo.rollback(:not_found)

          if entry.status != "unanalyzed" do
            :already_finalized
          else
            items = pipeline["items"] || []

            if items != [] do
              persist_pipeline_items(entry_id, items)
              recalc_entry_totals(entry_id)
            end

            from(e in Entry, where: e.id == ^entry_id)
            |> Repo.update_all(
              set: [status: pipeline["status"], status_reason: pipeline["status_reason"]]
            )

            :finalized
          end
        end,
        mode: :immediate
      )

    if result == {:ok, :finalized}, do: after_finalize(entry_id)

    result
  end

  defp after_finalize(entry_id) do
    case Repo.get(Entry, entry_id) do
      nil ->
        :ok

      %Entry{} = entry ->
        if entry.status in ~w(needs_review partial unanalyzed failed) do
          safe_emit("food.entry.needs_review", %{
            "entry_id" => entry.id,
            "status" => entry.status,
            "local_date" => entry.local_date,
            "input_modality" => entry.input_modality
          })
        end

        entry.local_date
        |> day_summary()
        |> then(&maybe_emit_over_budget(entry.local_date, &1))

        notify_analysis_completed(entry.id)
    end
  end

  @doc false
  def notify_analysis_completed(entry_id) do
    case Repo.get(Entry, entry_id) do
      %Entry{input_modality: modality, status: status} = entry
      when modality in ["image", "text"] and
             status in ["analyzed", "needs_review", "partial", "failed"] ->
        safe_emit("food.entry.analysis_completed", %{
          "completion_key" => "#{entry.id}|#{status}",
          "entry_id" => entry.id,
          "status" => status,
          "local_date" => entry.local_date,
          "input_modality" => entry.input_modality
        })

      _ ->
        :ok
    end
  end

  @doc """
  Insert resolved pipeline items as food_items rows (per-100g + consumed).
  `start_pos` continues the `position` numbering past any preserved items
  (reanalyze keeps manual rows in place).
  """
  def persist_pipeline_items(entry_id, items, start_pos \\ 0) do
    items
    |> Enum.with_index(start_pos)
    |> Enum.each(fn {r, idx} ->
      source_nutrients = r["nutrients_per_100g"] || %{}

      authoritative_row =
        source_nutrients
        |> Map.merge(Mcp.Food.Lookup.consumed_from_per_100g(source_nutrients, r["portion_g"]))
        |> Map.merge(%{"portion_g" => r["portion_g"], "identity_kind" => r["identity_kind"]})
        |> StatedNutrientProvenance.apply_to_row(r["stated_nutrient_provenance"])

      n =
        Map.take(
          authoritative_row,
          ~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g alcohol_per_100g)
        )

      consumed =
        Map.take(
          authoritative_row,
          ~w(kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml caffeine_mg alcohol_g)
        )

      # Solid-food moisture isn't hydration — only liquids contribute water_ml.
      water_ml = if r["identity_kind"] == "liquid", do: consumed["water_ml"], else: nil

      columns =
        ~w(entry_id position food_label identity_source identity_confidence identity_kind
           portion_source portion_confidence portion_g portion_desc nutrition_source
           nutrition_source_ref nutrition_data_type nutrition_match_score nutrition_confidence
           stated_nutrient_provenance kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g
           sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g
           alcohol_per_100g kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml
           caffeine_mg alcohol_g dish_role cuisine)

      values = [
        entry_id,
        idx,
        r["food_label"],
        r["identity_source"] || "llm",
        r["identity_confidence"],
        r["identity_kind"],
        r["portion_source"] || "llm",
        r["portion_confidence"],
        r["portion_g"],
        r["portion_desc"],
        r["nutrition_source"],
        r["nutrition_source_ref"],
        r["nutrition_data_type"],
        r["nutrition_match_score"],
        r["nutrition_confidence"],
        StatedNutrientProvenance.encode(r["stated_nutrient_provenance"]),
        n["kcal_per_100g"],
        n["protein_per_100g"],
        n["carbs_per_100g"],
        n["fat_per_100g"],
        n["sugar_per_100g"],
        n["fiber_per_100g"],
        n["sodium_per_100g"],
        n["water_per_100g"],
        n["caffeine_per_100g"],
        n["alcohol_per_100g"],
        consumed["kcal"],
        consumed["protein_g"],
        consumed["carbs_g"],
        consumed["fat_g"],
        consumed["sugar_g"],
        consumed["fiber_g"],
        consumed["sodium_mg"],
        water_ml,
        consumed["caffeine_mg"],
        consumed["alcohol_g"],
        r["dish_role"] || "unknown",
        r["cuisine"] || "other"
      ]

      Repo.query!(
        "INSERT INTO food_items (#{Enum.join(columns, ", ")}) VALUES (#{Enum.map_join(values, ",", fn _ -> "?" end)})",
        values
      )
    end)
  end

  # Shape the log response: full (entry+items+daily) or compact
  # (minimal_response). Both shapes lead with the same receipt so a client can
  # read acceptance without knowing which shape it asked for: `accepted` says
  # the meal is stored, `entry_id` and `client_request_id` are the correlation
  # handles, and `analysis` carries the state machine. A non-terminal state is
  # NOT a failure — without an explicit acceptance flag an agent reads a
  # macro-less payload as an error and retries into a duplicate.
  defp respond(entry_id, date, args) do
    {:ok, entry} = get_entry(entry_id)
    items = entry["items"] || []
    entry_fields = Map.delete(entry, "items")
    daily = day_summary(date)
    analysis = entry_fields["analysis"]

    # Unconditionally true, and deliberately so: `respond/3` is only reached
    # once the row is reserved, so a 200 from this tool always means the meal is
    # stored. Deriving it from analysis status instead would report
    # `accepted: false` for a *failed analysis of a stored meal* — pushing a
    # client to re-log and duplicate it, when the correct move is
    # `food_reanalyze_entry`. Storage outcome and analysis outcome are separate
    # facts; `analysis.state` carries the second one.
    receipt = %{
      "accepted" => true,
      "entry_id" => entry_id,
      "client_request_id" => args["client_request_id"],
      "status" => entry_fields["status"],
      "status_reason" => entry_fields["status_reason"],
      "analysis" => analysis
    }

    if args["minimal_response"] do
      receipt
      |> Map.merge(%{"item_count" => length(items), "daily_totals" => daily})
      |> drop_nil()
    else
      receipt
      |> Map.merge(%{"entry" => entry_fields, "items" => items, "daily_totals" => daily})
      |> drop_nil()
    end
  end

  # Checked against the BASE goal/remaining (workout eat-back adjustments don't
  # move the line). No goal set ⇒ no emit; subject is the date, so a
  # once-per-subject trigger fires on the first crossing only.
  defp maybe_emit_over_budget(date, daily) do
    with %{"remaining" => %{"kcal" => rem_kcal}, "goals" => %{"daily_kcal" => goal_kcal}} <-
           daily,
         true <- is_number(rem_kcal) and is_number(goal_kcal) and rem_kcal < 0 do
      safe_emit("food.day.over_budget", %{
        "local_date" => date,
        "kcal_total" => get_in(daily, ["totals", "kcal"]),
        "kcal_goal" => goal_kcal,
        "kcal_over" => -rem_kcal,
        "entries" => daily["entries"]
      })
    else
      _ -> :ok
    end
  end

  # A food log must never fail because of the triggers context (which itself
  # rescues); belt and suspenders.
  defp safe_emit(topic, payload) do
    Mcp.Triggers.emit(topic, payload)
    :ok
  rescue
    _ -> :ok
  end

  # ── writes (food:write — routine personal logging, not approval-gated) ──────

  @doc "Log a manual weight (Unix-ms timestamps, one per local date). {:ok, %{id, local_date}} | {:error, msg}."
  def log_weight(weight_kg, opts \\ %{}) do
    ts = opts[:logged_at] || now_ms()
    date = local_date_of(ts)

    changeset =
      %Weight{}
      |> Ecto.Changeset.change(%{
        logged_at: ts,
        local_date: date,
        weight_kg: weight_kg * 1.0,
        body_fat_pct: f(opts[:body_fat_pct]),
        source: "manual",
        notes: opts[:notes]
      })
      # ecto_sqlite3 synthesizes the constraint name from the violated columns,
      # not from the index's actual name (idx_weight_date_source).
      |> Ecto.Changeset.unique_constraint(:source, name: "weight_log_local_date_source_index")

    case Repo.insert(changeset) do
      {:ok, w} -> {:ok, %{"id" => w.id, "local_date" => date}}
      {:error, _} -> {:error, "Already logged a manual weight for #{date}; delete it first."}
    end
  end

  @doc "Log water as a 'structured' entry with a single Water item. Returns the day summary."
  def log_water(ml, opts \\ %{}) do
    crid = opts[:client_request_id]

    case crid && entry_by_crid(crid) do
      %Entry{} = existing ->
        {:ok, %{"entry_id" => existing.id, "daily_totals" => day_summary(existing.local_date)}}

      _ ->
        ts = opts[:eaten_at] || now_ms()
        date = local_date_of(ts)

        {:ok, entry_id} =
          Repo.transaction(fn ->
            entry =
              Repo.insert!(%Entry{
                client_request_id: crid,
                logged_at: now_ms(),
                eaten_at: ts,
                local_date: date,
                input_modality: "structured",
                status: "analyzed"
              })

            Repo.insert!(%Item{
              entry_id: entry.id,
              position: 0,
              food_label: "Water",
              identity_source: "structured",
              identity_kind: "liquid",
              portion_source: "user",
              nutrition_source: "manual",
              water_ml: ml * 1.0
            })

            recalc_entry_totals(entry.id)
            entry.id
          end)

        {:ok, %{"entry_id" => entry_id, "daily_totals" => day_summary(date)}}
    end
  end

  @doc "Set/version daily goals (never updates in place; effective_from defaults to today)."
  def set_goals(args) do
    eff = args["effective_from"] || today_local_date()

    g =
      Repo.insert!(%Goal{
        effective_from: eff,
        daily_kcal: f(args["daily_kcal"]),
        daily_protein_g: f(args["daily_protein_g"]),
        daily_carbs_g: f(args["daily_carbs_g"]),
        daily_fat_g: f(args["daily_fat_g"]),
        daily_sugar_g: f(args["daily_sugar_g"]),
        daily_fiber_g: f(args["daily_fiber_g"]),
        daily_water_ml: f(args["daily_water_ml"]),
        daily_caffeine_mg: f(args["daily_caffeine_mg"]),
        weight_kg: f(args["weight_kg"]),
        target_deficit_kcal: f(args["target_deficit_kcal"]),
        notes: args["notes"],
        created_at: now_ms()
      })

    {:ok, %{"id" => g.id, "effective_from" => eff}}
  end

  @doc "Single-row profile upsert; omitted fields keep their existing value."
  def set_user_profile(args) do
    existing = Repo.get(Profile, 1)

    merged = %{
      height_cm: f(args["height_cm"]) || (existing && existing.height_cm),
      date_of_birth: args["date_of_birth"] || (existing && existing.date_of_birth),
      sex: args["sex"] || (existing && existing.sex),
      activity_level: args["activity_level"] || (existing && existing.activity_level),
      notes: args["notes"] || (existing && existing.notes),
      updated_at: now_ms()
    }

    case existing do
      nil -> Repo.insert!(struct(%Profile{id: 1}, merged))
      p -> p |> Ecto.Changeset.change(merged) |> Repo.update!()
    end

    {:ok, user_profile()}
  end

  @doc "Recompute an entry's total_* rollups from its items."
  def recalc_entry_totals(entry_id) do
    t =
      from(i in Item,
        where: i.entry_id == ^entry_id,
        select: %{
          kcal: sum(i.kcal),
          protein_g: sum(i.protein_g),
          carbs_g: sum(i.carbs_g),
          fat_g: sum(i.fat_g),
          sugar_g: sum(i.sugar_g),
          fiber_g: sum(i.fiber_g),
          sodium_mg: sum(i.sodium_mg),
          water_ml: sum(i.water_ml),
          caffeine_mg: sum(i.caffeine_mg),
          alcohol_g: sum(i.alcohol_g)
        }
      )
      |> Repo.one()

    from(e in Entry, where: e.id == ^entry_id)
    |> Repo.update_all(
      set: [
        total_kcal: t.kcal,
        total_protein_g: t.protein_g,
        total_carbs_g: t.carbs_g,
        total_fat_g: t.fat_g,
        total_sugar_g: t.sugar_g,
        total_fiber_g: t.fiber_g,
        total_sodium_mg: t.sodium_mg,
        total_water_ml: t.water_ml,
        total_caffeine_mg: t.caffeine_mg,
        total_alcohol_g: t.alcohol_g
      ]
    )
  end

  def now_ms, do: System.system_time(:millisecond)

  def local_date_of(ms) do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} ->
        case DateTime.shift_zone(dt, tz) do
          {:ok, local} -> local |> DateTime.to_date() |> Date.to_iso8601()
          _ -> dt |> DateTime.to_date() |> Date.to_iso8601()
        end

      _ ->
        today_local_date()
    end
  end

  defp entry_by_crid(crid) do
    Repo.one(from(e in Entry, where: e.client_request_id == ^crid, limit: 1))
  end

  defp f(nil), do: nil
  defp f(n) when is_integer(n), do: n * 1.0
  defp f(n) when is_float(n), do: n

  defp f(s) when is_binary(s),
    do:
      case(Float.parse(s),
        do: (
          {x, _} -> x
          :error -> nil
        )
      )

  defp remaining(_totals, nil), do: nil

  defp remaining(totals, %Goal{} = g) do
    %{
      "kcal" => sub(g.daily_kcal, totals.kcal),
      "protein_g" => sub(g.daily_protein_g, totals.protein_g),
      "carbs_g" => sub(g.daily_carbs_g, totals.carbs_g),
      "fat_g" => sub(g.daily_fat_g, totals.fat_g),
      "water_ml" => sub(g.daily_water_ml, totals.water_ml)
    }
    |> drop_nil()
  end

  defp sub(nil, _), do: nil
  defp sub(goal, used), do: Float.round(goal - (used || 0.0), 1)

  # ── entries ───────────────────────────────────────────────────────────────────

  @doc "List entries. opts: %{date | start & end, status, limit}. Default = today."
  def list_entries(opts \\ %{}) do
    limit = (opts[:limit] || 50) |> min(200) |> max(1)

    q = from(e in Entry, order_by: [desc: e.eaten_at], limit: ^limit)
    q = if s = opts[:status], do: where(q, [e], e.status == ^s), else: q

    q =
      cond do
        opts[:start] && opts[:end] ->
          where(q, [e], e.local_date >= ^opts[:start] and e.local_date <= ^opts[:end])

        opts[:date] ->
          where(q, [e], e.local_date == ^opts[:date])

        opts[:start] ->
          where(q, [e], e.local_date >= ^opts[:start])

        true ->
          where(q, [e], e.local_date == ^today_local_date())
      end

    Repo.all(q) |> Enum.map(&shape_entry/1)
  end

  @doc """
  Per-day intake totals over a local-date window (both bounds inclusive). One row
  per day that HAS entries — days without any logged entry are absent (missing
  data, not zero), which is what cross-context consumers like `Mcp.Insights` need
  to stay honest about unlogged days. Returns
  `[%{"date", "kcal", "caffeine_mg", "entries"}]`, oldest first.
  """
  def daily_totals(from, to) when is_binary(from) and is_binary(to) do
    from(e in Entry,
      where: e.local_date >= ^from and e.local_date <= ^to,
      group_by: e.local_date,
      order_by: e.local_date,
      select: %{
        date: e.local_date,
        kcal: coalesce(sum(e.total_kcal), 0.0),
        caffeine_mg: coalesce(sum(e.total_caffeine_mg), 0.0),
        entries: count(e.id)
      }
    )
    |> Repo.all()
    |> Enum.map(fn r ->
      %{
        "date" => r.date,
        "kcal" => Float.round(r.kcal * 1.0, 1),
        "caffeine_mg" => Float.round(r.caffeine_mg * 1.0, 1),
        "entries" => r.entries
      }
    end)
  end

  @doc "Entries flagged for review (status in needs_review/partial/unanalyzed/failed), newest first."
  def get_needs_review(limit \\ 50) do
    limit = limit |> min(200) |> max(1)

    from(e in Entry,
      where: e.status in ["needs_review", "partial", "unanalyzed", "failed"],
      order_by: [desc: e.eaten_at],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(&shape_entry/1)
  end

  @doc "One entry with its line items."
  def get_entry(id) do
    case Repo.get(Entry, id) do
      nil ->
        {:error, "no entry ##{id}"}

      entry ->
        items =
          from(i in Item, where: i.entry_id == ^id, order_by: [asc: i.position])
          |> Repo.all()
          |> Enum.map(&shape_item/1)

        {:ok, entry |> shape_entry() |> Map.put("items", items)}
    end
  end

  # ── goals / weight / profile ──────────────────────────────────────────────────

  @doc "The active goal: most recent effective_from <= date (default today)."
  def active_goal(date \\ nil) do
    date = date || today_local_date()

    from(g in Goal,
      where: g.effective_from <= ^date,
      order_by: [desc: g.effective_from, desc: g.id],
      limit: 1
    )
    |> Repo.one()
  end

  def goals do
    case active_goal() do
      nil -> nil
      g -> shape_goal(g)
    end
  end

  def weight_history(opts \\ %{}) do
    limit = (opts[:limit] || 30) |> min(366) |> max(1)

    # Bound local_date in SQL (before LIMIT) so a historical window doesn't get
    # truncated by the newest-`limit` cap — callers like the unified weight series
    # rely on getting the matching rows for the requested window, not just recent ones.
    from(w in Weight, order_by: [desc: w.local_date, desc: w.logged_at], limit: ^limit)
    |> maybe_where_date_gte(opts[:from])
    |> maybe_where_date_lte(opts[:to])
    |> Repo.all()
    |> Enum.map(fn w ->
      %{
        "local_date" => w.local_date,
        "weight_kg" => w.weight_kg,
        "body_fat_pct" => w.body_fat_pct,
        "source" => w.source,
        "notes" => w.notes
      }
      |> drop_nil()
    end)
  end

  defp maybe_where_date_gte(q, from) when is_binary(from) and from != "",
    do: from(w in q, where: w.local_date >= ^from)

  defp maybe_where_date_gte(q, _), do: q

  defp maybe_where_date_lte(q, to) when is_binary(to) and to != "",
    do: from(w in q, where: w.local_date <= ^to)

  defp maybe_where_date_lte(q, _), do: q

  def user_profile do
    case Repo.get(Profile, 1) do
      nil ->
        nil

      p ->
        %{
          "height_cm" => p.height_cm,
          "date_of_birth" => p.date_of_birth,
          "sex" => p.sex,
          "activity_level" => p.activity_level,
          "notes" => p.notes
        }
        |> drop_nil()
    end
  end

  # ── shaping ───────────────────────────────────────────────────────────────────

  defp shape_entry(%Entry{} = e) do
    entry =
      %{
        "id" => e.id,
        "local_date" => e.local_date,
        "eaten_at" => e.eaten_at,
        "meal_type" => e.meal_type,
        "input_modality" => e.input_modality,
        "status" => e.status,
        "status_reason" => e.status_reason,
        "notes" => e.notes,
        "has_image" => e.image_storage != nil,
        "kcal" => e.total_kcal,
        "protein_g" => e.total_protein_g,
        "carbs_g" => e.total_carbs_g,
        "fat_g" => e.total_fat_g,
        "sugar_g" => e.total_sugar_g,
        "fiber_g" => e.total_fiber_g,
        "sodium_mg" => e.total_sodium_mg,
        "water_ml" => e.total_water_ml,
        "caffeine_mg" => e.total_caffeine_mg,
        "alcohol_g" => e.total_alcohol_g
      }
      |> drop_nil()

    if e.input_modality in ["image", "text"] do
      Map.put(entry, "analysis", analysis_state(e))
    else
      entry
    end
  end

  # `poll_tool` is spelled out because the state alone does not tell a client
  # what to do next, and a client that does not know how to wait retries.
  defp analysis_state(%Entry{status: status})
       when status in ["analyzed", "needs_review", "partial"] do
    %{"state" => "complete", "message" => "Food analysis is complete."}
  end

  defp analysis_state(%Entry{status: "failed"}) do
    %{
      "state" => "failed",
      "message" => "Food analysis failed; food_reanalyze_entry can retry it.",
      "retry_tool" => "food_reanalyze_entry"
    }
  end

  defp analysis_state(%Entry{status_reason: reason}) when is_binary(reason) do
    cond do
      String.starts_with?(reason, "analysis running") ->
        pending("running", "Food analysis is running.")

      String.starts_with?(reason, "analysis retry scheduled") ->
        pending("retrying", "Food analysis will retry.")

      reason == @analysis_queued ->
        pending("queued", "Food analysis is queued.")

      true ->
        pending("pending", "Food analysis is pending.")
    end
  end

  defp analysis_state(_entry), do: pending("pending", "Food analysis is pending.")

  defp pending(state, message) do
    %{
      "state" => state,
      "message" => message <> " The entry is stored; this is not an error.",
      "poll_tool" => "food_get_entry"
    }
  end

  defp shape_item(%Item{} = i) do
    %{
      "food_label" => i.food_label,
      "portion_g" => i.portion_g,
      "portion_desc" => i.portion_desc,
      "identity_source" => i.identity_source,
      "nutrition_source" => i.nutrition_source,
      "dish_role" => i.dish_role,
      "cuisine" => i.cuisine,
      "kcal" => i.kcal,
      "protein_g" => i.protein_g,
      "carbs_g" => i.carbs_g,
      "fat_g" => i.fat_g,
      "sugar_g" => i.sugar_g,
      "fiber_g" => i.fiber_g,
      "sodium_mg" => i.sodium_mg,
      "water_ml" => i.water_ml,
      "caffeine_mg" => i.caffeine_mg,
      "alcohol_g" => i.alcohol_g,
      "notes" => i.notes
    }
    |> drop_nil()
  end

  defp shape_goal(%Goal{} = g) do
    %{
      "effective_from" => g.effective_from,
      "daily_kcal" => g.daily_kcal,
      "daily_protein_g" => g.daily_protein_g,
      "daily_carbs_g" => g.daily_carbs_g,
      "daily_fat_g" => g.daily_fat_g,
      "daily_sugar_g" => g.daily_sugar_g,
      "daily_fiber_g" => g.daily_fiber_g,
      "daily_water_ml" => g.daily_water_ml,
      "daily_caffeine_mg" => g.daily_caffeine_mg,
      "weight_kg" => g.weight_kg,
      "target_deficit_kcal" => g.target_deficit_kcal
    }
    |> drop_nil()
  end

  defp round_macros(totals) do
    Map.new(@macro_fields, fn k -> {to_string(k), Float.round(Map.get(totals, k) || 0.0, 1)} end)
  end

  defp drop_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
end
