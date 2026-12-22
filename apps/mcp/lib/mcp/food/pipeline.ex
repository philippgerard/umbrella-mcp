defmodule Mcp.Food.Pipeline do
  @moduledoc """
  Food analysis pipeline (ported from the earlier TypeScript server's `pipeline.ts`). This slice
  covers the barcode path, which short-circuits LLM identification: a barcode
  resolves directly via Open Food Facts, falling back to USDA's Branded data set,
  and produces a single high-confidence resolved item. The text/photo
  identify→price→verify path (`run/1`) lands with the LLM identifier slice.
  """
  alias Mcp.Food.{Identify, Lookup, NutrientBounds, Off, Usda}
  alias Mcp.Repos.Food, as: Repo

  @doc """
  Run the identify→price→status path for a text description. Returns
  `%{"status", "items", "status_reason"}`. Every fuzzy database candidate is
  batch-verified for semantic identity before valid user-stated nutrient fields
  are overlaid. Barcode, complete stated-label, and exact confirmed-memory paths
  remain authoritative and skip semantic verification.
  """
  def run(input) do
    case Identify.identify(input) do
      {:error, reason} ->
        %{
          "status" => "unanalyzed",
          "status_reason" => "identify_failed: #{reason}",
          "items" => []
        }

      {:ok, []} ->
        %{"status" => "failed", "status_reason" => "identifier returned no items", "items" => []}

      {:ok, items} ->
        results = Enum.map(items, &{&1, Lookup.resolve_item(&1, apply_stated_nutrients: false)})
        resolved_pairs = for {it, {:ok, r}} <- results, do: {it, r}
        failed = for {it, {:error, msg}} <- results, do: "#{it["label"]}: #{msg}"

        cond do
          resolved_pairs == [] ->
            %{
              "status" => "failed",
              "status_reason" => "no items resolved: #{Enum.join(failed, "; ")}",
              "items" => []
            }

          true ->
            resolved =
              resolved_pairs
              |> maybe_verify(input[:entry_id])
              |> Enum.map(fn {it, r} ->
                r
                |> Lookup.apply_stated_nutrients(it)
                |> strip_internal_resolution_context()
              end)

            %{
              "status" => status_of(resolved, failed),
              "status_reason" => if(failed != [], do: "partial: #{Enum.join(failed, "; ")}"),
              "items" => resolved
            }
            |> Enum.reject(fn {_k, v} -> is_nil(v) end)
            |> Map.new()
        end
    end
  end

  @verify_db_sources ["off", "usda", "ciqual"]

  # Every fuzzy DB match is semantically verified. Lexical score and data type can
  # rank candidates, but neither the fuzzy provider match nor an LLM verdict is
  # owner authority. Even a semantically consistent match or complete correction
  # stays review-required until owner confirmation. A correction becomes an atomic
  # LLM nutrient vector tagged `llm-corrected-from:<ref>`; user-stated fields overlay
  # after verification. Verdicts persist only when tied to a stored entry.
  defp maybe_verify(pairs, entry_id) do
    indexed = Enum.with_index(pairs)

    to_verify =
      for {{it, r}, idx} <- indexed,
          r["nutrition_source"] in @verify_db_sources,
          r["identity_source"] != "barcode",
          do: {idx, it, r}

    if to_verify == [] do
      pairs
    else
      inputs = Enum.map(to_verify, fn {_idx, it, r} -> verify_input(it, r) end)
      batch = Identify.verify_matches(inputs)
      verdicts = batch["verdicts"]

      corrections =
        to_verify
        |> Enum.with_index()
        |> Enum.reduce(%{}, fn {{idx, it, r}, k}, acc ->
          case apply_verdict(r, Enum.at(verdicts, k), it) do
            nil -> acc
            new_r -> Map.put(acc, idx, new_r)
          end
        end)

      if entry_id && batch["ok"], do: persist_verdicts(entry_id, verdicts, inputs, batch["model"])

      Enum.map(indexed, fn {{it, r}, idx} -> {it, Map.get(corrections, idx, r)} end)
    end
  end

  defp verify_input(it, r) do
    n = r["nutrients_per_100g"]

    %{
      "identifier_label" => it["label"],
      "identifier_kind" => it["identity_kind"],
      "portion_g" => r["_normalized_portion_g"] || it["portion_g"],
      "db_label" => r["_matched_db_label"] || r["food_label"],
      "db_source" => r["nutrition_source"],
      "db_data_type" => r["nutrition_data_type"],
      "db_per_100g" =>
        Map.take(
          n,
          ~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g alcohol_per_100g)
        )
    }
  end

  defp apply_verdict(r, nil, _identified), do: Map.put(r, "nutrition_confidence", "low")

  # A schema-bypassing response can still carry a boolean rejection. Honor the
  # rejection so the mismatched database vector cannot leak, but do not trust an
  # unverified correction payload: clear the complete supported vector instead.
  defp apply_verdict(r, %{"verified" => false, "consistent" => false}, identified) do
    apply_verdict(
      r,
      %{
        "consistent" => false,
        "corrected_per_100g" =>
          Map.new(
            ~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g alcohol_per_100g),
            &{&1, nil}
          )
      },
      identified
    )
  end

  defp apply_verdict(r, %{"verified" => false}, _identified),
    do: Map.put(r, "nutrition_confidence", "low")

  defp apply_verdict(
         r,
         %{"consistent" => false, "corrected_per_100g" => c},
         _identified
       )
       when is_map(c) do
    %{
      r
      | "portion_g" => r["_normalized_portion_g"],
        "portion_desc" => r["_normalized_portion_desc"],
        "portion_source" => r["_normalized_portion_source"] || "llm",
        "portion_confidence" => r["_normalized_portion_confidence"],
        "nutrients_per_100g" => c,
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:#{r["nutrition_source_ref"]}",
        "nutrition_data_type" =>
          if(r["nutrition_data_type"],
            do: "#{r["nutrition_data_type"]} (verifier rejected)",
            else: "llm-corrected"
          ),
        "nutrition_match_score" => 0,
        # A complete correction can be useful, but it is still generated from
        # untrusted fuzzy-provider context and has no owner-confirmed authority.
        "nutrition_confidence" => "low"
    }
  end

  # An explicit semantic rejection remains authoritative even if a malformed or
  # legacy verifier response omitted the correction object. Drop every nutrient
  # from the rejected row and make the item review-required.
  defp apply_verdict(r, %{"consistent" => false}, identified) do
    apply_verdict(
      r,
      %{
        "corrected_per_100g" =>
          Map.new(
            ~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g alcohol_per_100g),
            &{&1, nil}
          )
      },
      identified
    )
  end

  defp apply_verdict(r, %{"consistent" => true}, _identified),
    do: Map.put(r, "nutrition_confidence", "low")

  defp strip_internal_resolution_context(item) do
    Map.drop(item, [
      "_matched_db_label",
      "_normalized_portion_g",
      "_normalized_portion_desc",
      "_normalized_portion_source",
      "_normalized_portion_confidence",
      "_volume_density_g_per_ml"
    ])
  end

  defp persist_verdicts(entry_id, verdicts, inputs, model) do
    now = System.system_time(:millisecond)

    Repo.transaction(fn ->
      inputs
      |> Enum.with_index()
      |> Enum.each(fn {vi, k} ->
        v = Enum.at(verdicts, k)

        if v && v["verified"] do
          consistent = if v["consistent"], do: 1, else: 0

          corrected =
            if v["consistent"] == false && v["correction_valid"] == true &&
                 complete_core?(v["corrected_per_100g"]),
               do: 1,
               else: 0

          Repo.query!(
            "INSERT INTO verify_verdicts (entry_id, item_label, db_label, db_source, consistent, corrected, reason, model, created_at) VALUES (?,?,?,?,?,?,?,?,?)",
            [
              entry_id,
              vi["identifier_label"],
              vi["db_label"],
              vi["db_source"],
              consistent,
              corrected,
              v["reason"],
              model,
              now
            ]
          )
        end
      end)
    end)
  rescue
    _ -> :ok
  end

  defp complete_core?(nutrients) when is_map(nutrients) do
    Enum.all?(~w(kcal_per_100g protein_per_100g carbs_per_100g fat_per_100g), fn key ->
      is_number(nutrients[key]) and nutrients[key] >= 0
    end)
  end

  defp complete_core?(_), do: false

  # Any LLM nutrient vector requires owner review, including verifier-generated
  # corrections. Consistent fuzzy provider matches are lowered to low confidence
  # by `apply_verdict/2`, while authoritative labels, barcodes, and exact confirmed
  # memories retain their own high-confidence paths.
  defp status_of(resolved, failed) do
    any_llm = Enum.any?(resolved, &(&1["nutrition_source"] == "llm"))

    any_low =
      Enum.any?(resolved, fn r ->
        r["nutrition_confidence"] == "low" or r["portion_confidence"] == "low"
      end)

    cond do
      failed != [] -> "partial"
      any_llm or any_low -> "needs_review"
      true -> "analyzed"
    end
  end

  @doc """
  Resolve a barcode to a single priced item. `grams_consumed`/`portion_desc` are
  the user-stated portion (both nil for the read-only `lookup_barcode` preview).
  Returns `%{"status" => ..., "items" => [resolved], "status_reason" => ...}`.
  """
  def barcode_pipeline(barcode, grams_consumed \\ nil, portion_desc \\ nil)
      when is_binary(barcode) do
    off = Off.product(barcode)

    cond do
      off["chosen"] ->
        barcode_result(off_item(off, grams_consumed, portion_desc), grams_consumed)

      true ->
        # USDA carries GTIN/UPC on some Branded rows — a limited barcode fallback.
        usda = Usda.search([barcode], branded: true)

        if usda["chosen"] do
          barcode_result(usda_item(usda, grams_consumed, portion_desc), grams_consumed)
        else
          %{
            "status" => "failed",
            "items" => [],
            "status_reason" => "barcode #{barcode} not found in OFF or USDA"
          }
        end
    end
  end

  @doc false
  def off_item(%{"chosen" => c, "alternatives" => alts}, grams, desc) do
    {grams, _portion_valid?} = bounded_barcode_portion(grams)
    {nutrients, bounds_valid?} = bounded_provider_nutrients(c["nutriments"])
    nutrition_valid? = bounds_valid? and not Lookup.kcal_incoherent(nutrients)

    %{
      "food_label" => c["food_label"],
      "identity_source" => "barcode",
      "identity_kind" => "branded",
      "identity_confidence" => "high",
      "dish_role" => "unknown",
      "cuisine" => "other",
      "portion_g" => grams,
      "portion_desc" => desc,
      "portion_source" => "user",
      "portion_confidence" => if(grams != nil, do: "high", else: "low"),
      "nutrition_source" => "off",
      "nutrition_source_ref" => c["source_ref"],
      "nutrition_data_type" => c["data_type"],
      "nutrition_match_score" => 1,
      "nutrition_confidence" => if(nutrition_valid?, do: "high", else: "low"),
      "nutrients_per_100g" => nutrients,
      "alternatives" => Enum.map(alts, &alt/1)
    }
  end

  @doc false
  def usda_item(%{"chosen" => c, "match_score" => score, "alternatives" => alts}, grams, desc) do
    {grams, _portion_valid?} = bounded_barcode_portion(grams)
    {nutrients, bounds_valid?} = bounded_provider_nutrients(c["nutriments"])
    nutrition_valid? = bounds_valid? and not Lookup.kcal_incoherent(nutrients)

    %{
      "food_label" => c["food_label"],
      "identity_source" => "barcode",
      "identity_kind" => "branded",
      "identity_confidence" => "high",
      "dish_role" => "unknown",
      "cuisine" => "other",
      "portion_g" => grams,
      "portion_desc" => desc,
      "portion_source" => if(grams != nil, do: "user", else: "llm"),
      "portion_confidence" => if(grams != nil, do: "high", else: "low"),
      "nutrition_source" => "usda",
      "nutrition_source_ref" => c["source_ref"],
      "nutrition_data_type" => c["data_type"],
      "nutrition_match_score" => score,
      "nutrition_confidence" => if(nutrition_valid?, do: "high", else: "low"),
      "nutrients_per_100g" => nutrients,
      "alternatives" => Enum.map(alts, &alt/1)
    }
  end

  defp barcode_result(item, grams) do
    nutrition_valid? = item["nutrition_confidence"] == "high"
    portion_valid? = is_nil(grams) or NutrientBounds.valid_portion?(grams)

    if nutrition_valid? and portion_valid? do
      %{"status" => "analyzed", "items" => [item]}
    else
      %{
        "status" => "needs_review",
        "status_reason" => "barcode data fell outside supported numeric bounds",
        "items" => [item]
      }
    end
  end

  defp bounded_barcode_portion(nil), do: {nil, true}

  defp bounded_barcode_portion(value) do
    if NutrientBounds.valid_portion?(value), do: {value, true}, else: {nil, false}
  end

  defp bounded_provider_nutrients(values) when is_map(values) do
    {sanitized, valid?} = NutrientBounds.sanitize_per_100g(values)
    {Map.take(sanitized, Map.keys(values)), valid?}
  end

  defp bounded_provider_nutrients(_values), do: {%{}, false}

  defp alt(a) do
    %{
      "source" => a["source"],
      "source_ref" => a["source_ref"],
      "data_type" => a["data_type"],
      "food_label" => a["food_label"],
      "score" => 0
    }
  end
end
