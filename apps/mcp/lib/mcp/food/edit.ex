defmodule Mcp.Food.Edit do
  @moduledoc """
  Entry / item mutation + correction tools (ported from the MUTATION section of
  the earlier TypeScript server's `mcp-server.ts`): update / delete entries and items, confirm an
  item's macros, and reanalyze an entry. Edits are journalled to `item_revisions`,
  portion-only edits rescale derived macros from the stored per-100g, and a
  nutrient correction flips the item to `manual`. A previously unconfirmed
  vector remains review-required until all populated nutrient fields are edited
  or the owner confirms the whole item; only then is it remembered.
  """
  alias Mcp.Food

  alias Mcp.Food.{
    Entry,
    Image,
    Lookup,
    Memory,
    NutrientBounds,
    Pipeline,
    StatedNutrientProvenance
  }

  alias Mcp.Repos.Food, as: Repo

  @item_fields ~w(food_label portion_g portion_desc kcal protein_g carbs_g fat_g
                  sugar_g fiber_g sodium_mg water_ml caffeine_mg alcohol_g notes)
  @nutrient_fields ~w(kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml caffeine_mg alcohol_g)
  @whole_nutrition_override "__confirmed_nutrition_vector__"
  @max_residual_reconciliation_segment 8
  @memory_write_event [:mcp, :food, :edit, :memory_write]
  @per_100g_by_nutrient %{
    "kcal" => "kcal_per_100g",
    "protein_g" => "protein_per_100g",
    "carbs_g" => "carbs_per_100g",
    "fat_g" => "fat_per_100g",
    "sugar_g" => "sugar_per_100g",
    "fiber_g" => "fiber_per_100g",
    "sodium_mg" => "sodium_per_100g",
    "water_ml" => "water_per_100g",
    "caffeine_mg" => "caffeine_per_100g",
    "alcohol_g" => "alcohol_per_100g"
  }
  @identity_columns ~w(food_label identity_source identity_confidence identity_kind)
  @portion_columns ~w(portion_g portion_desc portion_source portion_confidence)
  @nutrition_columns ~w(nutrition_source nutrition_source_ref nutrition_data_type
                        nutrition_match_score nutrition_confidence kcal_per_100g
                        protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g
                        fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g
                        alcohol_per_100g stated_nutrient_provenance
                        kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml
                        caffeine_mg alcohol_g)
  @context_columns ~w(dish_role cuisine)

  # ── entries ───────────────────────────────────────────────────────────────────

  @doc "Update entry-level fields (meal_type, eaten_at, notes, status). Returns the entry+items."
  def update_entry(args) do
    id = args["id"]
    {sets, params} = build_entry_update(args)

    cond do
      is_nil(id) ->
        {:error, "id is required."}

      sets == [] ->
        {:error, "No fields to update."}

      true ->
        Repo.query!(
          "UPDATE food_entries SET #{Enum.join(sets, ", ")} WHERE id = ?",
          params ++ [id]
        )

        Food.get_entry(id)
    end
  end

  @doc "Delete an entry and all its items (+ best-effort image cleanup). Returns %{deleted}."
  def delete_entry(id) do
    img = one_value("SELECT image_local_path FROM food_entries WHERE id = ?", [id])

    n =
      Repo.transaction(fn ->
        Repo.query!(
          "DELETE FROM item_revisions WHERE item_id IN (SELECT id FROM food_items WHERE entry_id = ?)",
          [id]
        )

        Repo.query!("DELETE FROM food_items WHERE entry_id = ?", [id])
        %{num_rows: n} = Repo.query!("DELETE FROM food_entries WHERE id = ?", [id])
        n
      end)
      |> elem(1)

    if n > 0 and is_binary(img), do: Image.delete_image_file(img)
    {:ok, %{"deleted" => n}}
  end

  defp build_entry_update(args) do
    {[], []}
    |> maybe_set("meal_type", Food.normalize_meal_type(args["meal_type"]))
    |> maybe_eaten_at(args["eaten_at"])
    |> maybe_set("notes", args["notes"])
    |> maybe_set("status", args["status"])
  end

  defp maybe_eaten_at(acc, nil), do: acc

  defp maybe_eaten_at({sets, params}, ms) do
    {sets ++ ["eaten_at = ?", "local_date = ?"], params ++ [ms, Food.local_date_of(ms)]}
  end

  defp maybe_set(acc, _col, nil), do: acc
  defp maybe_set({sets, params}, col, val), do: {sets ++ ["#{col} = ?"], params ++ [val]}

  # ── items ─────────────────────────────────────────────────────────────────────

  @doc """
  Update item fields. Every explicit field is recorded as a manual override so a
  non-forced reanalysis preserves the edited row. Setting any nutrient also flips
  nutrition_source=manual. A portion-only
  edit rescales the derived macros from the stored per-100g. A previously
  unconfirmed vector is remembered only after all populated nutrient fields are
  edited or the whole item is confirmed. Returns %{item}.
  """
  def update_item(args) do
    id = args["id"]

    with :ok <- validate_item_update(args),
         before when not is_nil(before) <- item_row(id),
         true <- validate_normalized_update(args, before) do
      result =
        Repo.transaction(
          fn ->
            current = item_row(id) || Repo.rollback(:not_found)
            validate_normalized_update(args, current) || Repo.rollback(:invalid_nutrition_basis)
            {sets, params, touched} = build_item_update(args, current)

            if sets == [] do
              Repo.rollback(:no_fields)
            else
              journal(id, "manual_edit", current)

              %{num_rows: 1} =
                Repo.query!(
                  "UPDATE food_items SET #{Enum.join(sets, ", ")} WHERE id = ?",
                  params ++ [id]
                )

              Food.recalc_entry_totals(current["entry_id"])
              maybe_complete_owner_review(current["entry_id"], :field_edit)
              after_row = item_row(id)

              if complete_manual_nutrient_vector?(current, after_row, touched),
                do: remember_from_absolutes(after_row)

              after_row
            end
          end,
          mode: :immediate
        )

      case result do
        {:ok, after_row} ->
          {:ok, %{"item" => after_row}}

        {:error, :not_found} ->
          {:error, "Item not found."}

        {:error, :no_fields} ->
          {:error, "No fields to update."}

        {:error, :invalid_nutrition_basis} ->
          invalid_item_update_error()

        {:error, :memory_conflict} ->
          memory_conflict_error()

        {:error, :memory_write_failed} ->
          memory_write_error(:update)

        {:error, _reason} ->
          memory_write_error(:update)
      end
    else
      nil -> {:error, "Item not found."}
      false -> invalid_item_update_error()
      {:error, _message} = error -> error
    end
  rescue
    _error in [Exqlite.Error, DBConnection.ConnectionError] ->
      {:error, "Item update could not be saved; no changes were applied."}
  end

  @doc """
  Pin an item's macros as user-confirmed (manual) so the verifier / reanalyze
  won't re-correct them, and remember the label→macros mapping. Returns %{item}.
  """
  def confirm_item(id) do
    result =
      Repo.transaction(
        fn ->
          before = item_row(id) || Repo.rollback(:not_found)
          confirmable_nutrient_vector?(before) || Repo.rollback(:no_nutrients)
          journal(id, "correction", before)

          confirmed_overrides =
            (decode_overrides(before["manual_overrides"]) ++ [@whole_nutrition_override])
            |> Enum.uniq()
            |> Jason.encode!()

          {per100_sets, per100_params} = confirmation_per100_updates(before)

          %{num_rows: 1} =
            Repo.query!(
              "UPDATE food_items SET nutrition_source = 'manual', nutrition_confidence = 'high', manual_overrides = ?#{per100_sets} WHERE id = ?",
              [confirmed_overrides | per100_params] ++ [id]
            )

          maybe_complete_owner_review(before["entry_id"], :whole_item_confirmation)
          after_row = item_row(id)
          remember_confirmed_item(after_row)
          after_row
        end,
        mode: :immediate
      )

    case result do
      {:error, :not_found} ->
        {:error, "Item not found."}

      {:error, :no_nutrients} ->
        {:error, "Item has no usable nutrient vector to confirm; add the known nutrients first."}

      {:error, :memory_conflict} ->
        memory_conflict_error()

      {:error, :memory_write_failed} ->
        memory_write_error(:confirmation)

      {:error, _reason} ->
        memory_write_error(:confirmation)

      {:ok, after_row} ->
        {:ok, %{"item" => after_row}}
    end
  rescue
    _error in [Exqlite.Error, DBConnection.ConnectionError] ->
      {:error, "Item confirmation could not be saved; no changes were applied."}
  end

  @doc "Delete an item; if its entry becomes empty, the entry is deleted too. Returns %{deleted, entry_deleted}."
  def delete_item(id) do
    case one_value("SELECT entry_id FROM food_items WHERE id = ?", [id]) do
      nil ->
        {:error, "Item not found."}

      entry_id ->
        {img, entry_deleted} =
          Repo.transaction(fn ->
            Repo.query!("DELETE FROM item_revisions WHERE item_id = ?", [id])
            Repo.query!("DELETE FROM food_items WHERE id = ?", [id])

            if one_value("SELECT COUNT(*) FROM food_items WHERE entry_id = ?", [entry_id]) == 0 do
              img =
                one_value("SELECT image_local_path FROM food_entries WHERE id = ?", [entry_id])

              Repo.query!("DELETE FROM food_entries WHERE id = ?", [entry_id])
              {img, true}
            else
              Food.recalc_entry_totals(entry_id)
              maybe_complete_owner_review(entry_id, :item_deleted)
              {nil, false}
            end
          end)
          |> elem(1)

        if entry_deleted and is_binary(img), do: Image.delete_image_file(img)
        {:ok, %{"deleted" => 1, "entry_deleted" => entry_deleted}}
    end
  end

  defp build_item_update(args, before) do
    provided = for f <- @item_fields, (v = args[f]) != nil, do: {f, v}
    sets = for {f, _} <- provided, do: "#{f} = ?"
    params = for {_, v} <- provided, do: v
    touched = for {f, _} <- provided, f in @nutrient_fields, do: f
    edited_fields = Enum.map(provided, &elem(&1, 0))

    existing_overrides = decode_overrides(before["manual_overrides"])

    # Historical whole-item confirmations predate manual_overrides and are
    # distinguishable as manual rows with an empty override list. Carry that
    # authority forward explicitly before recording a later metadata edit.
    existing_overrides =
      if legacy_whole_confirmation?(before, existing_overrides),
        do: existing_overrides ++ [@whole_nutrition_override],
        else: existing_overrides

    merged_overrides =
      (existing_overrides ++ edited_fields)
      |> Enum.uniq()

    {sets, params} =
      if edited_fields == [] do
        {sets, params}
      else
        {sets ++ ["manual_overrides = ?"], params ++ [Jason.encode!(merged_overrides)]}
      end

    {sets, params} =
      if args["portion_g"] != nil and rescale_eligible?(before) do
        provenance_fields =
          before["stated_nutrient_provenance"]
          |> StatedNutrientProvenance.decode()
          |> provenance_nutrient_fields()

        {rescale_sets, rescale_params} =
          rescale_sets(before, args["portion_g"], touched ++ provenance_fields)

        {sets ++ rescale_sets, params ++ rescale_params}
      else
        {sets, params}
      end

    {sets, params} =
      if args["food_label"] != nil do
        {sets ++ ["identity_source = ?", "identity_confidence = ?"], params ++ ["manual", "high"]}
      else
        {sets, params}
      end

    {sets, params} =
      cond do
        args["portion_g"] != nil ->
          {sets ++ ["portion_source = ?", "portion_confidence = ?"], params ++ ["manual", "high"]}

        args["portion_desc"] != nil ->
          # A description is authoritative as text, but it does not make a
          # missing or estimated numeric portion quantifiable.
          {sets ++ ["portion_source = ?"], params ++ ["manual"]}

        true ->
          {sets, params}
      end

    {sets, params} =
      if touched != [] do
        confidence =
          if unconfirmed_nutrition_row?(before) and
               (estimated_nutrients_remain?(before, args, merged_overrides) or
                  not usable_nutrient_vector_after?(before, args)),
             do: "low",
             else: "high"

        {sets ++ ["nutrition_source = ?", "nutrition_confidence = ?"],
         params ++ ["manual", confidence]}
      else
        {sets, params}
      end

    {sets, params} = add_manual_per100_updates(sets, params, args, before, touched)
    {sets, params} = add_stated_provenance_updates(sets, params, args, before, touched)

    {sets, params, touched}
  end

  # Rescale derived nutrients from the stored per-100g via the canonical scaler.
  # Genuine manual items stay pinned; memory-priced items carry per-100g and rescale.
  defp rescale_eligible?(before) do
    before["nutrition_source"] != "manual" or
      String.starts_with?(to_string(before["nutrition_source_ref"]), "memory:") or
      field_scoped_manual_nutrients?(before) or
      whole_manual_nutrient_vector?(before, decode_overrides(before["manual_overrides"]))
  end

  defp rescale_sets(before, new_portion, excluded_fields) do
    excluded_fields = Enum.uniq(excluded_fields ++ decode_overrides(before["manual_overrides"]))
    consumed = Lookup.consumed_from_per_100g(per100g_cols(before), new_portion)

    macro =
      for c <- ~w(kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg caffeine_mg alcohol_g),
          c not in excluded_fields,
          (v = consumed[c]) != nil,
          do: {c, v}

    water_value =
      cond do
        is_number(consumed["water_ml"]) ->
          consumed["water_ml"]

        is_number(before["water_ml"]) and is_number(before["portion_g"]) and
            before["portion_g"] > 0 ->
          Float.round(before["water_ml"] * (new_portion / before["portion_g"]) * 1.0, 1)

        true ->
          nil
      end

    water =
      if "water_ml" not in excluded_fields and before["identity_kind"] == "liquid" and
           is_number(water_value),
         do: [{"water_ml", water_value}],
         else: []

    all = macro ++ water
    {Enum.map(all, fn {c, _} -> "#{c} = ?" end), Enum.map(all, fn {_, v} -> v end)}
  end

  # Portion edits make a previously absolute-only total claim normalizable.
  # Reapply the valid field-scoped payload after ordinary scaling; an explicit
  # manual nutrient edit in the same request remains the stronger, latest input.
  defp add_stated_provenance_updates(sets, params, args, before, touched) do
    if args["portion_g"] != nil and
         StatedNutrientProvenance.present?(before["stated_nutrient_provenance"]) do
      row =
        before
        |> Map.put("portion_g", args["portion_g"])
        |> StatedNutrientProvenance.apply_to_row(before["stated_nutrient_provenance"])

      fields =
        before["stated_nutrient_provenance"]
        |> StatedNutrientProvenance.decode()
        |> provenance_nutrient_fields()
        |> Enum.reject(&(&1 in touched or &1 in decode_overrides(before["manual_overrides"])))

      updates =
        Enum.flat_map(fields, fn consumed_field ->
          per_100g_field = @per_100g_by_nutrient[consumed_field]

          [{consumed_field, row[consumed_field]}] ++
            if(is_binary(per_100g_field), do: [{per_100g_field, row[per_100g_field]}], else: [])
        end)

      {sets ++ Enum.map(updates, fn {field, _value} -> "#{field} = ?" end),
       params ++ Enum.map(updates, &elem(&1, 1))}
    else
      {sets, params}
    end
  end

  defp provenance_nutrient_fields(%{"fields" => fields}), do: Map.keys(fields)
  defp provenance_nutrient_fields(_provenance), do: []

  # Keep the stored per-100g representation aligned with each explicit consumed
  # nutrient edit. A numeric zero is scale-independent and remains zero even
  # without a portion; a nonzero total without a portion has no valid per-100g
  # representation and therefore clears the rejected/estimated source value.
  defp add_manual_per100_updates(sets, params, args, before, touched) do
    portion_g = args["portion_g"] || before["portion_g"]

    updates =
      for field <- touched,
          per_100g_field = @per_100g_by_nutrient[field],
          is_binary(per_100g_field) do
        value = args[field]

        per_100g =
          cond do
            value == 0 ->
              0

            is_number(value) and is_number(portion_g) and portion_g > 0 ->
              Float.round(value * 100 / portion_g * 1.0, 6)

            true ->
              nil
          end

        {per_100g_field, per_100g}
      end

    {
      sets ++ Enum.map(updates, fn {field, _value} -> "#{field} = ?" end),
      params ++ Enum.map(updates, &elem(&1, 1))
    }
  end

  # Confirmation preserves existing per-100g values. Explicit consumed edits
  # are canonicalized against the portion that was current when the owner
  # confirmed them; older consumed-only fields gain the same stable basis when
  # possible so a later reanalysis can scale them without consulting its fresh
  # portion.
  defp confirmation_per100_updates(row) do
    portion_g = row["portion_g"]
    nutrient_overrides = nutrient_override_fields(row)

    updates =
      for field <- @nutrient_fields,
          per_100g_field = @per_100g_by_nutrient[field],
          is_binary(per_100g_field),
          value = row[field],
          per_100g =
            confirmation_per100_value(
              value,
              row[per_100g_field],
              portion_g,
              field in nutrient_overrides
            ),
          is_number(per_100g) do
        {per_100g_field, per_100g}
      end

    case updates do
      [] ->
        {"", []}

      _ ->
        {", " <> Enum.map_join(updates, ", ", fn {field, _value} -> "#{field} = ?" end),
         Enum.map(updates, &elem(&1, 1))}
    end
  end

  defp confirmation_per100_value(value, _current, _portion_g, true) when value == 0, do: 0

  defp confirmation_per100_value(value, _current, portion_g, true)
       when is_number(value) and is_number(portion_g) and portion_g > 0,
       do: Float.round(value * 100 / portion_g * 1.0, 6)

  defp confirmation_per100_value(_value, _current, _portion_g, true), do: nil

  defp confirmation_per100_value(_value, current, _portion_g, false) when is_number(current),
    do: nil

  defp confirmation_per100_value(value, _current, _portion_g, false) when value == 0, do: 0

  defp confirmation_per100_value(value, _current, portion_g, false)
       when is_number(value) and is_number(portion_g) and portion_g > 0,
       do: Float.round(value * 100 / portion_g * 1.0, 6)

  defp confirmation_per100_value(_value, _current, _portion_g, false), do: nil

  defp confirmed_per100g(row, portion_g) do
    Enum.reduce(@per_100g_by_nutrient, per100g_cols(row), fn {field, per_100g_field}, acc ->
      current = acc[per_100g_field]
      consumed = row[field]

      cond do
        is_number(current) ->
          acc

        consumed == 0 ->
          Map.put(acc, per_100g_field, 0)

        is_number(consumed) and is_number(portion_g) and portion_g > 0 ->
          Map.put(acc, per_100g_field, Float.round(consumed * 100 / portion_g * 1.0, 6))

        true ->
          acc
      end
    end)
  end

  # ── reanalyze ─────────────────────────────────────────────────────────────────

  @doc """
  Re-run the analysis pipeline on an existing entry (barcode / text / local image).
  Manually-edited items are preserved and replace their regenerated counterparts
  unless `force`. Returns the entry+items.
  """
  def reanalyze_entry(id, force \\ false) do
    case Repo.get(Entry, id) do
      nil ->
        {:error, "Entry not found."}

      entry ->
        case reanalyze_pipeline(entry, id) do
          {:error, msg} ->
            {:error, msg}

          {:ok, pipeline} ->
            case Repo.transaction(
                   fn ->
                     current_entry = Repo.get(Entry, id) || Repo.rollback(:not_found)

                     existing = item_rows_for_entry(id)
                     pipeline = retain_barcode_portion(current_entry, pipeline, existing)

                     plan =
                       case reconciliation_plan(existing, pipeline["items"] || [], force) do
                         {:ok, plan} -> plan
                         {:error, reason} -> Repo.rollback(reason)
                       end

                     final_items = Enum.map(plan, &planned_item/1)
                     {status, status_reason} = reanalysis_outcome(pipeline, final_items)

                     Enum.each(existing, fn it ->
                       unless preserve_item?(it, force) do
                         journal(it["id"], "reanalyze", it)
                         Repo.query!("DELETE FROM food_items WHERE id = ?", [it["id"]])
                       end
                     end)

                     # The plan follows the fresh pipeline order, with preserved
                     # rows substituted in place for their regenerated counterpart.
                     # Updating preserved positions keeps future position-based
                     # reconciliation stable without replacing their row ids.
                     plan
                     |> Enum.with_index()
                     |> Enum.each(fn
                       {{:preserved, item}, position} ->
                         persist_reconciled_item(item, position)

                       {{:generated, item}, position} ->
                         Food.persist_pipeline_items(id, [item], position)
                     end)

                     Food.recalc_entry_totals(id)

                     Repo.query!(
                       "UPDATE food_entries SET status = ?, status_reason = ? WHERE id = ?",
                       [status, status_reason, id]
                     )
                   end,
                   mode: :immediate
                 ) do
              {:ok, _result} ->
                Food.notify_analysis_completed(id)
                Food.get_entry(id)

              {:error, :not_found} ->
                {:error, "Entry not found."}

              {:error, :ambiguous_reconciliation} ->
                {:error,
                 "Reanalysis could not safely reconcile manual items; no changes were applied. Use force only to replace all manual corrections."}

              {:error, _reason} ->
                {:error, "Could not persist the reanalysis result."}
            end
        end
    end
  end

  defp reanalyze_pipeline(%Entry{input_modality: "barcode", raw_input: bc}, _id),
    do: {:ok, Pipeline.barcode_pipeline(bc, nil, nil)}

  defp reanalyze_pipeline(%Entry{input_modality: "text", raw_input: desc}, id),
    do: {:ok, Pipeline.run(%{description: desc, entry_id: id})}

  defp reanalyze_pipeline(
         %Entry{input_modality: "image", image_storage: "local", image_local_path: rel} = entry,
         id
       )
       when is_binary(rel) do
    case File.read(Image.local_path(rel)) do
      {:ok, bytes} ->
        {:ok, Pipeline.run(%{description: entry.raw_input, image_bytes: bytes, entry_id: id})}

      {:error, reason} ->
        {:error, "Failed to read local image: #{:file.format_error(reason)}"}
    end
  end

  defp reanalyze_pipeline(%Entry{input_modality: "image"}, _id),
    do:
      {:error,
       "Entry has input_modality=image but no local image on disk; archived reanalysis is not supported yet."}

  defp reanalyze_pipeline(%Entry{input_modality: m}, _id),
    do: {:error, "Cannot reanalyze input_modality=#{m}."}

  defp retain_barcode_portion(
         %Entry{input_modality: "barcode"},
         %{"items" => [fresh]} = pipeline,
         existing
       ) do
    case Enum.find(existing, fn item ->
           item["portion_source"] in ["user", "manual"] and is_number(item["portion_g"]) and
             item["portion_g"] > 0
         end) do
      nil ->
        pipeline

      prior ->
        refreshed =
          Map.merge(fresh, %{
            "portion_g" => prior["portion_g"],
            "portion_desc" => prior["portion_desc"],
            "portion_source" => prior["portion_source"] || "user",
            "portion_confidence" => prior["portion_confidence"] || "high"
          })

        %{pipeline | "items" => [refreshed]}
    end
  end

  defp retain_barcode_portion(_entry, pipeline, _existing), do: pipeline

  defp preserve_item?(_it, true), do: false

  defp preserve_item?(it, false) do
    it["nutrition_source"] == "manual" or overrides_present?(it["manual_overrides"]) or
      StatedNutrientProvenance.present?(it["stated_nutrient_provenance"])
  end

  defp overrides_present?(nil), do: false
  defp overrides_present?(j) when is_binary(j), do: j not in ["", "[]", "null"]
  defp overrides_present?(_), do: false

  # A non-forced reanalysis still regenerates the whole meal. Match all old rows,
  # including rows that will be regenerated, so exact identities establish
  # ordering anchors around owner-authoritative rows. Barcode and exact memory
  # provenance may bridge a rename; rejected/fuzzy provider provenance never
  # does. Residual position/semantic matching is accepted only when a bounded
  # segment has exactly one complete one-to-one alignment.
  defp reconciliation_plan(_existing, pipeline_items, true),
    do: {:ok, Enum.map(pipeline_items, &{:generated, &1})}

  defp reconciliation_plan(existing, pipeline_items, false) do
    preserved =
      existing
      |> Enum.filter(&preserve_item?(&1, false))
      |> Enum.sort_by(& &1["position"])

    all_matches = reconciliation_matches(existing, pipeline_items)

    matches =
      Enum.reduce(all_matches, %{}, fn {old_index, fresh_index}, acc ->
        item = Enum.at(existing, old_index)

        if preserve_item?(item, false),
          do: Map.put(acc, fresh_index, item),
          else: acc
      end)

    matched_ids = matches |> Map.values() |> MapSet.new(& &1["id"])

    unmatched_preserved = Enum.reject(preserved, &MapSet.member?(matched_ids, &1["id"]))
    matched_fresh_indexes = all_matches |> Map.values() |> MapSet.new()

    unmatched_fresh? =
      pipeline_items
      |> Enum.with_index()
      |> Enum.any?(fn {_item, index} -> not MapSet.member?(matched_fresh_indexes, index) end)

    if unmatched_preserved != [] and unmatched_fresh? do
      {:error, :ambiguous_reconciliation}
    else
      plan =
        pipeline_items
        |> Enum.with_index()
        |> Enum.map(fn {item, index} ->
          case Map.fetch(matches, index) do
            {:ok, preserved_item} ->
              {:preserved, reconcile_item_dimensions(preserved_item, item)}

            :error ->
              {:generated, item}
          end
        end)

      plan =
        Enum.reduce(unmatched_preserved, plan, fn item, acc ->
          position = item["position"] || length(acc)
          List.insert_at(acc, max(0, min(position, length(acc))), {:preserved, %{row: item}})
        end)

      {:ok, plan}
    end
  end

  defp reconciliation_matches(existing, pipeline_items) do
    old = existing |> Enum.with_index() |> Enum.map(fn {item, index} -> {index, item} end)
    fresh = pipeline_items |> Enum.with_index() |> Enum.map(fn {item, index} -> {index, item} end)

    %{}
    |> add_strong_matches(old, fresh, &authoritative_identity_key/1)
    |> add_strong_matches(old, fresh, &normalized_identity_key/1)
    |> add_residual_matches(old, fresh)
  end

  defp add_strong_matches(matches, old, fresh, key_fun) do
    used_old = MapSet.new(Map.keys(matches))
    used_fresh = MapSet.new(Map.values(matches))

    old_groups = strong_groups(old, used_old, key_fun)
    fresh_groups = strong_groups(fresh, used_fresh, key_fun)

    old_groups
    |> Map.keys()
    |> Enum.filter(&Map.has_key?(fresh_groups, &1))
    |> Enum.sort()
    |> Enum.reduce(matches, fn key, acc ->
      strong_group_pairs(old_groups[key], fresh_groups[key])
      |> Enum.reduce(acc, fn {old_index, fresh_index}, pair_acc ->
        if Map.has_key?(pair_acc, old_index) or fresh_index in Map.values(pair_acc),
          do: pair_acc,
          else: Map.put(pair_acc, old_index, fresh_index)
      end)
    end)
  end

  defp strong_groups(entries, used_indexes, key_fun) do
    entries
    |> Enum.reject(fn {index, _item} -> MapSet.member?(used_indexes, index) end)
    |> Enum.reduce(%{}, fn {index, item}, acc ->
      case key_fun.(item) do
        nil -> acc
        key -> Map.update(acc, key, [{index, item}], &[{index, item} | &1])
      end
    end)
    |> Map.new(fn {key, group} -> {key, Enum.sort_by(group, &elem(&1, 0))} end)
  end

  # Equal-size groups describe repeated instances of the same strong identity
  # and pair in occurrence order. Unequal cardinality is ambiguous even when an
  # old persisted position happens to exist: an insertion or deletion may have
  # moved every later occurrence.
  defp strong_group_pairs(old_group, fresh_group) do
    if length(old_group) == length(fresh_group) do
      old_group
      |> Enum.zip(fresh_group)
      |> Enum.map(fn {{old_index, _}, {fresh_index, _}} -> {old_index, fresh_index} end)
    else
      []
    end
  end

  defp add_residual_matches(matches, old, fresh) do
    used_old = MapSet.new(Map.keys(matches))
    used_fresh = MapSet.new(Map.values(matches))

    anchors =
      matches
      |> Enum.sort_by(fn {old_index, fresh_index} -> {old_index, fresh_index} end)
      |> Enum.with_index()
      |> Enum.map(fn {{old_index, fresh_index}, anchor_id} ->
        {anchor_id, old_index, fresh_index}
      end)

    old_groups =
      old
      |> Enum.reject(fn {index, _item} -> MapSet.member?(used_old, index) end)
      |> Enum.group_by(fn {index, _item} -> anchor_signature(anchors, :old, index) end)

    fresh_groups =
      fresh
      |> Enum.reject(fn {index, _item} -> MapSet.member?(used_fresh, index) end)
      |> Enum.group_by(fn {index, _item} -> anchor_signature(anchors, :fresh, index) end)

    old_groups
    |> Map.keys()
    |> Enum.filter(&Map.has_key?(fresh_groups, &1))
    |> Enum.sort()
    |> Enum.reduce(matches, fn signature, acc ->
      unique_residual_pairs(old_groups[signature], fresh_groups[signature])
      |> Enum.reduce(acc, fn {old_index, fresh_index}, pair_acc ->
        Map.put(pair_acc, old_index, fresh_index)
      end)
    end)
  end

  defp anchor_signature(anchors, :old, index) do
    anchors
    |> Enum.filter(fn {_anchor_id, old_index, _fresh_index} -> old_index < index end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp anchor_signature(anchors, :fresh, index) do
    anchors
    |> Enum.filter(fn {_anchor_id, _old_index, fresh_index} -> fresh_index < index end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp unique_residual_pairs(old_group, fresh_group)
       when length(old_group) == length(fresh_group) and
              length(old_group) > 0 and
              length(old_group) <= @max_residual_reconciliation_segment do
    singleton? = length(old_group) == 1

    candidates =
      Map.new(old_group, fn {old_index, old_item} ->
        fresh_indexes =
          for {fresh_index, fresh_item} <- fresh_group,
              residual_counterpart?(
                old_index,
                old_item,
                fresh_index,
                fresh_item,
                singleton?
              ),
              do: fresh_index

        {old_index, fresh_indexes}
      end)

    case collect_residual_matchings(Map.keys(candidates), candidates, MapSet.new(), [], []) do
      [matching] -> matching
      _ -> []
    end
  end

  defp unique_residual_pairs(_old_group, _fresh_group), do: []

  # Collect at most two solutions: one is authoritative, zero or two means the
  # residual alignment is absent or ambiguous and must fail closed.
  defp collect_residual_matchings(_remaining, _candidates, _used, _matching, found)
       when length(found) >= 2,
       do: found

  defp collect_residual_matchings([], _candidates, _used, matching, found),
    do: [Enum.reverse(matching) | found]

  defp collect_residual_matchings(remaining, candidates, used, matching, found) do
    {old_index, available} =
      remaining
      |> Enum.map(fn old_index ->
        available = Enum.reject(candidates[old_index], &MapSet.member?(used, &1))
        {old_index, available}
      end)
      |> Enum.min_by(fn {old_index, available} -> {length(available), old_index} end)

    if available == [] do
      found
    else
      rest = List.delete(remaining, old_index)

      Enum.reduce_while(available, found, fn fresh_index, acc ->
        next =
          collect_residual_matchings(
            rest,
            candidates,
            MapSet.put(used, fresh_index),
            [{old_index, fresh_index} | matching],
            acc
          )

        if length(next) >= 2, do: {:halt, next}, else: {:cont, next}
      end)
    end
  end

  defp residual_counterpart?(old_index, left, fresh_index, right, singleton?) do
    semantic_counterpart?(left, right) or
      (compatible_slot_semantics?(left, right) and
         (singleton? or
            (not preserve_item?(left, false) and old_index == fresh_index)))
  end

  defp semantic_counterpart?(left, right),
    do: same_identity?(left, right) or identity_overlap?(left, right)

  defp normalized_identity_key(item) do
    case normalized_item_identity(item) do
      "" -> nil
      identity -> {:identity, identity}
    end
  end

  # Direct OFF refs represent the barcode path only while the identity is still
  # barcode-derived or was explicitly corrected by the owner. Exact memory refs
  # are already owner-confirmed keys. No other provider/verifier ref is identity.
  defp authoritative_identity_key(%{
         "nutrition_source_ref" => "memory:" <> key,
         "food_label" => food_label
       })
       when is_binary(food_label) do
    normalized_label = Memory.normalize_label(food_label)

    if key != "" and key == normalized_label,
      do: {:memory, normalized_label},
      else: nil
  end

  defp authoritative_identity_key(%{
         "nutrition_source_ref" => source_ref,
         "identity_source" => "barcode"
       })
       when is_binary(source_ref) do
    case String.split(source_ref, ":", parts: 2) do
      [source, ref] when source in ["off", "usda"] and ref != "" -> {:barcode, source, ref}
      _ -> nil
    end
  end

  defp authoritative_identity_key(_item), do: nil

  defp planned_item({:generated, item}), do: item
  defp planned_item({:preserved, %{final: item}}), do: item
  defp planned_item({:preserved, %{row: item}}), do: item

  # A matched row keeps its stable database identity, journal history, and only
  # the dimensions the owner explicitly made authoritative. Every untouched
  # dimension comes from the fresh pipeline result, so a notes/label/portion
  # correction cannot freeze stale nutrition (and vice versa).
  defp reconcile_item_dimensions(prior, fresh) do
    overrides = decode_overrides(prior["manual_overrides"])
    fresh_row = pipeline_item_to_row(fresh)

    stated_provenance =
      StatedNutrientProvenance.merge(
        prior["stated_nutrient_provenance"],
        fresh_row["stated_nutrient_provenance"]
      )

    final =
      fresh_row
      |> preserve_overridden_columns(prior, overrides)
      |> rescale_nutrition_from_per_100g()
      |> StatedNutrientProvenance.apply_to_row(stated_provenance)
      |> preserve_authoritative_nutrition(prior, overrides)
      |> Map.put("id", prior["id"])
      |> Map.put("entry_id", prior["entry_id"])
      |> Map.put("manual_overrides", prior["manual_overrides"])
      |> Map.put("stated_nutrient_provenance", StatedNutrientProvenance.encode(stated_provenance))

    %{row: prior, final: final}
  end

  defp preserve_overridden_columns(fresh, prior, overrides) do
    fresh
    |> maybe_preserve_columns(prior, @identity_columns, "food_label" in overrides)
    |> maybe_preserve_columns(prior, @portion_columns, "portion_g" in overrides)
    |> maybe_preserve_columns(
      prior,
      ["portion_desc"],
      "portion_desc" in overrides and "portion_g" not in overrides
    )
    |> maybe_preserve_columns(prior, ["notes"], "notes" in overrides)
  end

  defp preserve_authoritative_nutrition(fresh, prior, overrides) do
    nutrient_overrides = Enum.filter(overrides, &(&1 in @nutrient_fields))

    cond do
      whole_manual_nutrient_vector?(prior, overrides) ->
        preserve_whole_manual_nutrition(fresh, prior)

      nutrient_overrides != [] ->
        base_authoritative? = authoritative_nutrition_row?(fresh)

        fresh
        |> overlay_manual_nutrients(prior, nutrient_overrides)
        |> Map.put("nutrition_source", "manual")
        |> Map.put("nutrition_confidence", if(base_authoritative?, do: "high", else: "low"))

      true ->
        fresh
    end
  end

  defp preserve_whole_manual_nutrition(fresh, prior) do
    metadata =
      ~w(nutrition_source nutrition_source_ref nutrition_data_type nutrition_match_score)

    row =
      fresh
      |> copy_columns(prior, metadata)
      |> Map.put("nutrition_source", "manual")
      |> Map.put("nutrition_confidence", "high")

    {row, absolute_fallbacks} =
      Enum.reduce(@nutrient_fields, {row, []}, fn field, {acc, fallbacks} ->
        case @per_100g_by_nutrient[field] do
          nil ->
            {acc, [{field, prior[field]} | fallbacks]}

          per_100g_field ->
            prior_per_100g = prior[per_100g_field]
            prior_consumed = prior[field]

            cond do
              is_number(prior_per_100g) ->
                {Map.put(acc, per_100g_field, prior_per_100g), fallbacks}

              prior_consumed == 0 ->
                {Map.put(acc, per_100g_field, 0), [{field, 0} | fallbacks]}

              is_number(prior_consumed) and is_number(prior["portion_g"]) and
                  prior["portion_g"] > 0 ->
                per_100g = Float.round(prior_consumed * 100 / prior["portion_g"] * 1.0, 6)
                {Map.put(acc, per_100g_field, per_100g), fallbacks}

              is_number(prior_consumed) ->
                {Map.put(acc, per_100g_field, nil), [{field, prior_consumed} | fallbacks]}

              true ->
                {Map.put(acc, per_100g_field, nil), fallbacks}
            end
        end
      end)

    row = rescale_nutrition_from_per_100g(row)

    row =
      Enum.reduce(absolute_fallbacks, row, fn
        {_field, nil}, acc -> acc
        {field, value}, acc -> Map.put(acc, field, value)
      end)

    # A whole-item confirmation pins the per-100g vector. Individual consumed
    # nutrient edits that predate confirmation remain absolute overlays after
    # that vector is scaled to the final portion.
    overlay_manual_nutrients(row, prior, nutrient_override_fields(prior))
  end

  defp overlay_manual_nutrients(row, prior, nutrient_fields) do
    Enum.reduce(nutrient_fields, row, fn consumed_field, acc ->
      value = prior[consumed_field]
      per_100g_field = Map.get(@per_100g_by_nutrient, consumed_field)

      acc
      |> Map.put(consumed_field, value)
      |> put_manual_per_100g(per_100g_field, value)
    end)
  end

  defp put_manual_per_100g(row, nil, _value), do: row

  defp put_manual_per_100g(row, per_100g_field, value) do
    portion_g = row["portion_g"]

    per_100g =
      cond do
        value == 0 ->
          0

        is_number(value) and is_number(portion_g) and portion_g > 0 ->
          Float.round(value * 100 / portion_g * 1.0, 6)

        true ->
          nil
      end

    Map.put(row, per_100g_field, per_100g)
  end

  defp rescale_nutrition_from_per_100g(row) do
    nutrients = per100g_cols(row)

    consumed = Lookup.consumed_from_per_100g(nutrients, row["portion_g"])

    Enum.reduce(@nutrient_fields, row, fn field, acc ->
      value =
        if field == "water_ml" and row["identity_kind"] != "liquid",
          do: nil,
          else: consumed[field]

      Map.put(acc, field, value)
    end)
  end

  defp maybe_preserve_columns(row, prior, columns, true), do: copy_columns(row, prior, columns)
  defp maybe_preserve_columns(row, _prior, _columns, false), do: row

  defp copy_columns(row, prior, columns) do
    Enum.reduce(columns, row, fn column, acc -> Map.put(acc, column, prior[column]) end)
  end

  defp pipeline_item_to_row(item) do
    nutrients = item["nutrients_per_100g"] || %{}
    consumed = Lookup.consumed_from_per_100g(nutrients, item["portion_g"])

    %{
      "food_label" => item["food_label"],
      "identity_source" => item["identity_source"] || "llm",
      "identity_confidence" => item["identity_confidence"],
      "identity_kind" => item["identity_kind"],
      "portion_g" => item["portion_g"],
      "portion_desc" => item["portion_desc"],
      "portion_source" => item["portion_source"] || "llm",
      "portion_confidence" => item["portion_confidence"],
      "nutrition_source" => item["nutrition_source"],
      "nutrition_source_ref" => item["nutrition_source_ref"],
      "nutrition_data_type" => item["nutrition_data_type"],
      "nutrition_match_score" => item["nutrition_match_score"],
      "nutrition_confidence" => item["nutrition_confidence"],
      "kcal_per_100g" => nutrients["kcal_per_100g"],
      "protein_per_100g" => nutrients["protein_per_100g"],
      "carbs_per_100g" => nutrients["carbs_per_100g"],
      "fat_per_100g" => nutrients["fat_per_100g"],
      "sugar_per_100g" => nutrients["sugar_per_100g"],
      "fiber_per_100g" => nutrients["fiber_per_100g"],
      "sodium_per_100g" => nutrients["sodium_per_100g"],
      "water_per_100g" => nutrients["water_per_100g"],
      "caffeine_per_100g" => nutrients["caffeine_per_100g"],
      "alcohol_per_100g" => nutrients["alcohol_per_100g"],
      "kcal" => consumed["kcal"],
      "protein_g" => consumed["protein_g"],
      "carbs_g" => consumed["carbs_g"],
      "fat_g" => consumed["fat_g"],
      "sugar_g" => consumed["sugar_g"],
      "fiber_g" => consumed["fiber_g"],
      "sodium_mg" => consumed["sodium_mg"],
      "water_ml" => if(item["identity_kind"] == "liquid", do: consumed["water_ml"], else: nil),
      "caffeine_mg" => consumed["caffeine_mg"],
      "alcohol_g" => consumed["alcohol_g"],
      "dish_role" => item["dish_role"] || "unknown",
      "cuisine" => item["cuisine"] || "other",
      "stated_nutrient_provenance" =>
        StatedNutrientProvenance.encode(item["stated_nutrient_provenance"]),
      "notes" => nil
    }
  end

  defp persist_reconciled_item(%{row: prior, final: final}, position) do
    columns =
      @identity_columns ++ @portion_columns ++ @nutrition_columns ++ @context_columns ++ ["notes"]

    journal(prior["id"], "reanalyze", prior)

    Repo.query!(
      "UPDATE food_items SET position = ?, #{Enum.map_join(columns, ", ", &"#{&1} = ?")} WHERE id = ?",
      [position | Enum.map(columns, &final[&1])] ++ [prior["id"]]
    )
  end

  defp persist_reconciled_item(%{row: item}, position) do
    Repo.query!("UPDATE food_items SET position = ? WHERE id = ?", [position, item["id"]])
  end

  # Reconciliation can remove the candidate that made the fresh pipeline
  # review-required, or retain a manual row whose confidence still needs review.
  # Derive the final status from the rows that will actually remain. Preserve
  # partial/failed/unanalyzed outcomes because they also describe missing items.
  defp reanalysis_outcome(%{"status" => status} = pipeline, _items)
       when status in ["partial", "failed", "unanalyzed"],
       do: {status, pipeline["status_reason"]}

  # The direct barcode pipeline is an established authoritative identity path;
  # its preview may omit a portion and still intentionally reports analyzed.
  defp reanalysis_outcome(
         %{"status" => "analyzed"} = pipeline,
         [%{"identity_source" => "barcode"}]
       ),
       do: {"analyzed", pipeline["status_reason"]}

  defp reanalysis_outcome(pipeline, items) do
    status =
      cond do
        items == [] -> pipeline["status"] || "failed"
        Enum.any?(items, &review_required_item?/1) -> "needs_review"
        true -> "analyzed"
      end

    reason = if status == pipeline["status"], do: pipeline["status_reason"]
    {status, reason}
  end

  defp review_required_item?(item) do
    not authoritative_nutrition_row?(item) or item["portion_confidence"] == "low"
  end

  # Owner review closes only an existing needs-review state and only when every
  # persisted item is now authoritative enough. Partial/failed/unanalyzed states
  # also describe missing pipeline work and are never cleared by an item edit.
  defp maybe_complete_owner_review(entry_id, _review_kind) do
    items = item_rows_for_entry(entry_id)

    if one_value("SELECT status FROM food_entries WHERE id = ?", [entry_id]) == "needs_review" and
         not Enum.any?(items, &review_required_item?/1) do
      Repo.query!(
        "UPDATE food_entries SET status = 'analyzed', status_reason = NULL WHERE id = ?",
        [entry_id]
      )
    end

    :ok
  end

  defp complete_manual_nutrient_vector?(_before_row, _after_row, []), do: false

  defp complete_manual_nutrient_vector?(_before_row, after_row, _touched),
    do: whole_manual_nutrient_vector?(after_row, decode_overrides(after_row["manual_overrides"]))

  defp unconfirmed_nutrition_row?(row) do
    not authoritative_nutrition_row?(row)
  end

  defp authoritative_nutrition_row?(row) do
    overrides = decode_overrides(row["manual_overrides"])

    cond do
      whole_manual_nutrient_vector?(row, overrides) ->
        true

      row["nutrition_source"] == "llm" ->
        false

      row["nutrition_source"] == "manual" ->
        row["nutrition_confidence"] == "high" and field_scoped_base_authoritative?(row)

      row["nutrition_confidence"] == "low" ->
        false

      unconfirmed_nutrition_ref?(row["nutrition_source_ref"]) ->
        row["identity_source"] == "barcode"

      true ->
        row["nutrition_confidence"] in ["medium", "high"]
    end
  end

  defp whole_manual_nutrient_vector?(row, overrides) do
    nutrient_overrides = Enum.filter(overrides, &(&1 in @nutrient_fields))

    row["nutrition_source"] == "manual" and usable_nutrient_vector?(row) and
      (@whole_nutrition_override in overrides or legacy_whole_confirmation?(row, overrides) or
         Enum.all?(@nutrient_fields, &(&1 in overrides)) or
         (nutrient_overrides != [] and
            not estimated_nutrients_remain?(row, %{}, nutrient_overrides)))
  end

  defp legacy_whole_confirmation?(row, overrides) do
    row["nutrition_source"] == "manual" and usable_nutrient_vector?(row) and
      @whole_nutrition_override not in overrides and legacy_confirmation_revision?(row["id"])
  end

  defp legacy_confirmation_revision?(item_id) when is_integer(item_id) do
    one_value(
      "SELECT 1 FROM item_revisions WHERE item_id = ? AND reason = 'correction' LIMIT 1",
      [item_id]
    ) == 1
  end

  defp legacy_confirmation_revision?(_item_id), do: false

  defp field_scoped_manual_nutrients?(row) do
    overrides = decode_overrides(row["manual_overrides"])

    row["nutrition_source"] == "manual" and nutrient_override_fields(row) != [] and
      not whole_manual_nutrient_vector?(row, overrides)
  end

  defp field_scoped_base_authoritative?(row) do
    ref = to_string(row["nutrition_source_ref"])

    row["identity_source"] == "barcode" or String.starts_with?(ref, "label:") or
      String.starts_with?(ref, "memory:")
  end

  defp nutrient_override_fields(row) do
    row["manual_overrides"]
    |> decode_overrides()
    |> Enum.filter(&(&1 in @nutrient_fields))
  end

  # Only populated, still-estimated fields keep a vector unconfirmed. Explicit
  # nil remains unknown and does not force an owner to invent a value merely to
  # confirm the nutrients that are actually present.
  defp estimated_nutrients_remain?(row, updates, overrides) do
    Enum.any?(@nutrient_fields, fn field ->
      consumed = if Map.has_key?(updates, field), do: updates[field], else: row[field]
      per_100g = row[Map.get(@per_100g_by_nutrient, field)]

      field not in overrides and (is_number(consumed) or is_number(per_100g))
    end)
  end

  defp unconfirmed_nutrition_ref?(source_ref) do
    ref = to_string(source_ref)

    String.starts_with?(ref, "llm") or
      Enum.any?(["off:", "usda:", "ciqual:"], &String.starts_with?(ref, &1))
  end

  defp usable_nutrient_vector?(row) do
    consumed_core? =
      Enum.all?(~w(kcal protein_g carbs_g fat_g), fn field ->
        is_number(row[field]) and row[field] >= 0
      end)

    per_100g_core? =
      Enum.all?(~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g), fn field ->
        is_number(row[field]) and row[field] >= 0
      end)

    consumed_core? or per_100g_core?
  end

  defp usable_nutrient_vector_after?(row, updates),
    do: row |> Map.merge(updates) |> usable_nutrient_vector?()

  defp same_identity?(left, right) do
    left_identity = normalized_item_identity(left)
    left_identity != "" and left_identity == normalized_item_identity(right)
  end

  defp identity_overlap?(left, right) do
    left_tokens = identity_tokens(left)
    right_tokens = identity_tokens(right)

    MapSet.size(left_tokens) > 0 and not MapSet.disjoint?(left_tokens, right_tokens)
  end

  defp normalized_item_identity(item) do
    item
    |> identity_tokens()
    |> Enum.sort()
    |> Enum.join(" ")
  end

  defp identity_tokens(item) do
    (item["food_label"] || item["label"])
    |> normalize_identity_label()
    |> String.split(" ", trim: true)
    |> Enum.reject(&(&1 in ~w(a an and food item of the with)))
    |> Enum.map(&normalize_identity_token/1)
    |> MapSet.new()
  end

  # Canonical decomposition makes accent-equivalent Latin labels comparable,
  # while retaining semantic marks and Unicode letters/numbers in other scripts.
  # Positions then disambiguate repeated equivalent labels in the one-to-one
  # reconciliation plan.
  defp normalize_identity_label(label) when is_binary(label) do
    Memory.normalize_label(label)
  end

  defp normalize_identity_label(_label), do: ""

  defp normalize_identity_token(token) do
    cond do
      String.length(token) > 4 and String.ends_with?(token, "ies") ->
        String.slice(token, 0..-4//1) <> "y"

      String.length(token) > 3 and String.ends_with?(token, "s") and
          not String.ends_with?(token, "ss") ->
        String.slice(token, 0..-2//1)

      true ->
        token
    end
  end

  # Position is the stable origin available to historical rows that have no
  # provider reference. Restrict that fallback to compatible structural roles
  # so ordinary synonym/translation drift reconciles exactly once.
  defp compatible_slot_semantics?(left, right) do
    compatible_slot_value?(left["identity_kind"], right["identity_kind"], "other") and
      compatible_slot_value?(left["dish_role"], right["dish_role"], "unknown")
  end

  defp compatible_slot_value?(left, right, unknown) do
    left = left || unknown
    right = right || unknown
    left == right or left == unknown or right == unknown
  end

  # ── shared helpers ──────────────────────────────────────────────────────────────

  defp validate_item_update(args) do
    portion_valid? =
      is_nil(args["portion_g"]) or NutrientBounds.valid_portion?(args["portion_g"])

    nutrients_valid? =
      Enum.all?(@nutrient_fields, fn field ->
        is_nil(args[field]) or NutrientBounds.valid_consumed?(field, args[field])
      end)

    if portion_valid? and nutrients_valid?, do: :ok, else: invalid_item_update_error()
  end

  defp validate_normalized_update(args, before) do
    portion = args["portion_g"] || before["portion_g"]
    provided_nutrients = Enum.reject(@nutrient_fields, &is_nil(args[&1]))

    cond do
      provided_nutrients == [] ->
        true

      is_number(portion) and not NutrientBounds.valid_portion?(portion) ->
        false

      true ->
        Enum.all?(@nutrient_fields, fn field ->
          case args[field] do
            nil ->
              true

            0 when is_nil(portion) ->
              true

            value when is_number(value) and is_number(portion) ->
              match?({:ok, _}, NutrientBounds.normalize_consumed(field, value, portion))

            value when is_number(value) ->
              NutrientBounds.valid_consumed?(field, value)

            _ ->
              false
          end
        end)
    end
  end

  defp invalid_item_update_error do
    {:error,
     "Invalid item quantity: portions must be positive and all nutrient values must be finite, non-negative, and within supported bounds."}
  end

  defp confirmable_nutrient_vector?(row) do
    portion_valid? = is_nil(row["portion_g"]) or NutrientBounds.valid_portion?(row["portion_g"])

    consumed_valid? =
      Enum.all?(@nutrient_fields, fn field ->
        NutrientBounds.valid_optional_consumed?(field, row[field])
      end)

    per_100g_valid? =
      Enum.all?(@per_100g_by_nutrient, fn {_field, per_100g_field} ->
        NutrientBounds.valid_optional_per_100g?(per_100g_field, row[per_100g_field])
      end)

    portion_valid? and consumed_valid? and per_100g_valid? and usable_nutrient_vector?(row)
  end

  defp journal(item_id, reason, prior_row) do
    Repo.query!(
      "INSERT INTO item_revisions (item_id, revised_at, reason, prior_state) VALUES (?,?,?,?)",
      [item_id, Food.now_ms(), reason, Jason.encode!(prior_row)]
    )
  end

  defp remember_from_absolutes(row) do
    pg = row["portion_g"]

    if is_number(pg) and pg > 0 do
      row
      |> Map.put("per100g", per100g_from_absolutes(row, 100 / pg))
      |> memory_payload()
      |> write_memory_or_rollback()
    end

    :ok
  end

  defp remember_confirmed_item(row) do
    pg = row["portion_g"]

    row
    |> Map.put("per100g", confirmed_per100g(row, pg))
    |> memory_payload()
    |> write_memory_or_rollback()
  end

  defp memory_payload(row) do
    %{
      "food_label" => row["food_label"],
      "nutrition_source" => "manual",
      "nutrition_source_ref" => row["nutrition_source_ref"],
      "per100g" => row["per100g"],
      "typical_portion_g" => row["portion_g"],
      "typical_portion_desc" => row["portion_desc"]
    }
  end

  defp write_memory_or_rollback(payload) do
    # This event intentionally carries no label or nutrient metadata. Besides
    # offering a privacy-safe transaction witness, it lets contention tests
    # prove that the memory write remains inside the item mutation boundary.
    :telemetry.execute(@memory_write_event, %{}, %{})

    case Memory.put(payload) do
      :ok -> :ok
      {:error, :key_conflict} -> Repo.rollback(:memory_conflict)
      _other -> Repo.rollback(:memory_write_failed)
    end
  rescue
    _error -> Repo.rollback(:memory_write_failed)
  end

  defp memory_conflict_error,
    do: {:error, "Food memory identity conflict; no changes were applied."}

  defp memory_write_error(:update),
    do: {:error, "Item update could not be saved; no changes were applied."}

  defp memory_write_error(:confirmation),
    do: {:error, "Item confirmation could not be saved; no changes were applied."}

  defp per100g_cols(row) do
    %{
      "kcal_per_100g" => row["kcal_per_100g"],
      "protein_per_100g" => row["protein_per_100g"],
      "carbs_per_100g" => row["carbs_per_100g"],
      "fat_per_100g" => row["fat_per_100g"],
      "sugar_per_100g" => row["sugar_per_100g"],
      "fiber_per_100g" => row["fiber_per_100g"],
      "sodium_per_100g" => row["sodium_per_100g"],
      "water_per_100g" => row["water_per_100g"],
      "caffeine_per_100g" => row["caffeine_per_100g"],
      "alcohol_per_100g" => row["alcohol_per_100g"]
    }
  end

  defp per100g_from_absolutes(row, f) do
    %{
      "kcal_per_100g" => scale(row["kcal"], f),
      "protein_per_100g" => scale(row["protein_g"], f),
      "carbs_per_100g" => scale(row["carbs_g"], f),
      "fat_per_100g" => scale(row["fat_g"], f),
      "sugar_per_100g" => scale(row["sugar_g"], f),
      "fiber_per_100g" => scale(row["fiber_g"], f),
      "sodium_per_100g" => scale(row["sodium_mg"], f),
      "water_per_100g" => scale(row["water_ml"], f),
      "caffeine_per_100g" => scale(row["caffeine_mg"], f),
      "alcohol_per_100g" => scale(row["alcohol_g"], f)
    }
  end

  defp scale(nil, _f), do: nil
  defp scale(v, f) when is_number(v), do: v * f
  defp scale(_v, _f), do: nil

  defp decode_overrides(nil), do: []

  defp decode_overrides(j) when is_binary(j) do
    case Jason.decode(j) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp decode_overrides(_), do: []

  defp item_row(id) do
    case Repo.query!("SELECT * FROM food_items WHERE id = ?", [id]) do
      %{rows: [row | _], columns: cols} -> cols |> Enum.zip(row) |> Map.new()
      _ -> nil
    end
  end

  defp item_rows_for_entry(entry_id) do
    %{rows: rows, columns: cols} =
      Repo.query!("SELECT * FROM food_items WHERE entry_id = ? ORDER BY position ASC", [entry_id])

    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end

  defp one_value(sql, params) do
    case Repo.query!(sql, params) do
      %{rows: [[v | _] | _]} -> v
      _ -> nil
    end
  end
end
