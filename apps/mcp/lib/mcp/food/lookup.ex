defmodule Mcp.Food.Lookup do
  @moduledoc """
  The pricing engine (ported from the earlier TypeScript server's `lookup.ts`). Takes ONE identified
  item (the LLM's `{label, kind, portion, cuisine}` — never macros) and resolves it
  to per-100g + consumed nutrition. Order of authority:

    1. on-pack / stated nutrition label (most authoritative — manufacturer's truth)
    2. personal food-memory (a previously user-confirmed mapping)
    3. fuzzy DB lookup — routed by kind+cuisine across OFF / USDA / CIQUAL, gated by
       lexical/form checks and then semantically verified by the pipeline
    4. LLM macro fallback (Atwater-repaired), flagged low-confidence → needs_review

  All maps are string-keyed (cache- and tool-output-ready). Portion adjustments
  (volumetric→mass density, conservative-high safety margin, serving-size resolve)
  and a two-sided Atwater kcal-coherence check guard the resulting nutrient vector.
  """
  alias Mcp.Food.{
    Caffeine,
    Ciqual,
    Memory,
    NutrientBounds,
    Off,
    StatedNutrientProvenance,
    Usda
  }

  @match_threshold 0.4
  @high_threshold 0.7

  # Volumetric→mass density (g/ml): the identifier reports drink/oil volume in ml
  # but it lands in portion_g as if grams; convert so dense liquids price right.
  @density_g_per_ml [
    {~r/\boil\b/, 0.92},
    {~r/\b(honey|syrup|molasses|agave|maple)\b/, 1.40},
    {~r/\b(vodka|whisk(e)?y|rum|gin|tequila|brandy|liqueur|spirit|schnaps|absinthe)\b/, 0.79},
    {~r/\b(wine|prosecco|champagne|sekt)\b/, 0.99},
    {~r/\b(milk|juice|soda|cola|smoothie|kefir|lemonade)\b/, 1.03}
  ]

  @serving_desc_re ~r/^\s*(\d+(?:[.,]\d+)?)?\s*(serving|portion|can|bottle|bar|piece|slice|pack|sachet|scoop|unit|stück|portionen?)s?\b/i

  # Generic cooking/state descriptors that carry no identity — stripped before the
  # plausibility check so "Fresh raspberries" isn't gated through on "fresh".
  @generic_adjectives ~w(fresh raw cooked dried frozen plain whole natural pure roasted
                         boiled steamed grilled baked fried canned preserved sliced chopped
                         minced ground mixed unsalted salted organic extra virgin pickled)
                      |> MapSet.new()

  @label_min_confidence MapSet.new(["medium", "high"])
  @max_accounted_mass_per_100g 105

  @stated_nutrient_fields [
    {"kcal", "kcal_per_100g"},
    {"protein_g", "protein_per_100g"},
    {"carbs_g", "carbs_per_100g"},
    {"fat_g", "fat_per_100g"},
    {"sugar_g", "sugar_per_100g"},
    {"fiber_g", "fiber_per_100g"},
    {"sodium_mg", "sodium_per_100g"},
    {"water_ml", "water_per_100g"},
    {"caffeine_mg", "caffeine_per_100g"},
    {"alcohol_g", "alcohol_per_100g"}
  ]
  @per_100g_fields Enum.map(@stated_nutrient_fields, &elem(&1, 1))

  @doc """
  Resolve one identified item to a priced ResolvedItem map.
  Returns `{:ok, item}` or `{:error, reason}` (caught per-item by the pipeline).
  """
  def resolve_item(identified, opts \\ []) do
    identified = sanitize_identified_portion(identified)
    raw_identified = identified
    raw_portion_g = identified["portion_g"]
    raw_portion_desc = identified["portion_desc"]
    label = identified["label"]
    kind = identified["identity_kind"]

    # (1) volumetric→mass density, then (2) an optional conservative-high safety margin.
    density_g = density_adjust_grams(label, identified["portion_g"], identified["portion_desc"])

    volume_density =
      if volumetric?(identified["portion_desc"]) and
           NutrientBounds.valid_portion?(identified["portion_g"]) and
           NutrientBounds.valid_portion?(density_g) and
           NutrientBounds.valid_density?(density_g / identified["portion_g"]),
         do: density_g / identified["portion_g"],
         else: nil

    portion_g = density_g
    safe_g = apply_safety_margin(portion_g, identified["portion_confidence"], safety_factor())

    {portion_g, portion_desc} =
      if safe_g != portion_g and portion_g != nil and safe_g != nil do
        pct = round((safe_g / portion_g - 1) * 100)
        desc = identified["portion_desc"]
        {safe_g, if(desc, do: "#{desc} (+#{pct}% est. margin)", else: "+#{pct}% est. margin")}
      else
        {portion_g, identified["portion_desc"]}
      end

    identified =
      Map.merge(identified, %{"portion_g" => portion_g, "portion_desc" => portion_desc})

    result =
      cond do
        # A sufficiently complete on-pack/stated label short-circuits lookup.
        # Partial claims continue through normal resolution and overlay only the
        # explicitly supplied fields afterward.
        (lbl =
           label_short_circuit(
             identified,
             raw_portion_g,
             raw_portion_desc,
             volume_density
           )) != nil ->
          {:ok, lbl}

        # Personal food-memory short-circuit (barcode still wins, handled in probes).
        (mem = memory_short_circuit(identified)) != nil ->
          {:ok, mem}

        true ->
          resolve_via_probes(identified, label, kind)
      end

    case result do
      {:ok, item} ->
        item =
          Map.merge(item, %{
            "_normalized_portion_g" => identified["portion_g"],
            "_normalized_portion_desc" => identified["portion_desc"],
            "_normalized_portion_source" => item["portion_source"] || "llm",
            "_normalized_portion_confidence" => identified["portion_confidence"],
            "_volume_density_g_per_ml" => volume_density
          })

        if Keyword.get(opts, :apply_stated_nutrients, true) do
          {:ok, item |> apply_stated_nutrients(raw_identified) |> drop_resolution_context()}
        else
          {:ok, item}
        end

      other ->
        other
    end
  end

  defp label_short_circuit(identified, raw_portion_g, raw_portion_desc, volume_density) do
    case identified["nutrition_label"] do
      nil ->
        nil

      nl ->
        basis = nl["basis"]
        label_portion_g = if basis == "total", do: raw_portion_g, else: identified["portion_g"]

        label_portion_desc =
          if basis == "total", do: raw_portion_desc, else: identified["portion_desc"]

        case label_to_per_100g(nl, label_portion_g, volume_density) do
          nil ->
            nil

          per100 ->
            caf = Caffeine.lookup_per_100g(identified["label"])

            nutriments =
              if caf && per100["caffeine_per_100g"] == nil,
                do: Map.put(per100, "caffeine_per_100g", caf["caffeine_per_100g"]),
                else: per100

            base_item(identified, identified["identity_kind"])
            |> Map.merge(%{
              "portion_g" => label_portion_g,
              "portion_desc" => label_portion_desc,
              "nutrition_source" => "label",
              "nutrition_source_ref" => "label:#{basis}",
              "nutrition_data_type" => "nutrition-label (#{basis})",
              "nutrition_match_score" => 1,
              "nutrition_confidence" => "high",
              "nutrients_per_100g" => nutriments,
              "alternatives" => []
            })
        end
    end
  end

  defp memory_short_circuit(identified) do
    if identified["barcode_hint"] do
      nil
    else
      case Memory.get(identified["label"]) do
        %{"kcal_per_100g" => kcal} = mem when kcal != nil -> memory_to_resolved(mem, identified)
        _ -> nil
      end
    end
  end

  defp resolve_via_probes(identified, label, kind) do
    probes = build_probes(identified, kind)

    case run_probes(probes, identified, label, kind) do
      {:ok, item} -> {:ok, item}
      :miss -> llm_fallback(identified, label, kind)
    end
  end

  # authoritative=true means the probe identifies the food (barcode); its label
  # wins and the plausibility gate is skipped. Fuzzy probes only price.
  defp build_probes(identified, kind) do
    terms = [identified["label"]]
    cuisine = identified["cuisine"] || "other"
    european = cuisine in ["italian", "french", "german", "mediterranean", "other"]

    barcode_probes =
      case identified["barcode_hint"] do
        nil -> []
        bc -> [{fn -> Off.product(bc) end, true}]
      end

    fuzzy =
      cond do
        kind == "branded" ->
          [
            {fn -> Off.search(terms, branded: true) end, false},
            {fn -> Usda.search(terms, branded: true) end, false}
          ]

        kind in ["generic", "liquid", "other"] ->
          if european do
            [
              {fn -> Ciqual.search(terms) end, false},
              {fn -> Usda.search(terms, branded: false) end, false},
              {fn -> Off.search(terms, branded: false) end, false}
            ]
          else
            [
              {fn -> Usda.search(terms, branded: false) end, false},
              {fn -> Ciqual.search(terms) end, false},
              {fn -> Off.search(terms, branded: false) end, false}
            ]
          end

        # homemade → straight to LLM macros
        true ->
          []
      end

    barcode_probes ++ fuzzy
  end

  defp run_probes([], _identified, _label, _kind), do: :miss

  defp run_probes([{run, authoritative} | rest], identified, label, kind) do
    r = run.()

    with %{"chosen" => chosen} when chosen != nil <- r,
         true <- r["match_score"] >= @match_threshold,
         true <- authoritative or is_plausible_match(label, chosen["food_label"]),
         # Form gate: a raw/whole-food identifier must not be priced by a Branded row.
         false <-
           not authoritative and kind in ["generic", "homemade"] and
             chosen["data_type"] == "Branded" do
      {:ok, build_db_item(identified, label, kind, r, chosen, authoritative)}
    else
      _ -> run_probes(rest, identified, label, kind)
    end
  end

  defp build_db_item(identified, label, kind, r, chosen, authoritative) do
    patched_nutriments = patch_caffeine(chosen["nutriments"], label, chosen["food_label"])
    {nutriments, bounds_valid?} = NutrientBounds.sanitize_per_100g(patched_nutriments)

    serving =
      apply_serving_size(identified["portion_g"], identified["portion_desc"], chosen["serving_g"])

    score = r["match_score"]

    base_item(identified, kind)
    |> Map.merge(%{
      "identity_source" => if(authoritative, do: "barcode", else: "llm"),
      "identity_confidence" =>
        if(authoritative, do: "high", else: identified["identity_confidence"]),
      # Keep the identifier's label for fuzzy hits. Retain the matched DB label
      # internally so the semantic verifier judges the actual candidate row.
      "food_label" => if(authoritative, do: chosen["food_label"], else: label),
      "portion_g" => if(serving, do: serving["portion_g"], else: identified["portion_g"]),
      "portion_confidence" =>
        if(serving, do: serving["portion_confidence"], else: identified["portion_confidence"]),
      "nutrition_source" => chosen["source"],
      "nutrition_source_ref" => chosen["source_ref"],
      "nutrition_data_type" => chosen["data_type"],
      "nutrition_match_score" => score,
      "nutrition_confidence" =>
        if(not bounds_valid? or kcal_incoherent(nutriments),
          do: "low",
          else: confidence_from_score(score)
        ),
      "nutrients_per_100g" => nutriments,
      "alternatives" => Enum.map(r["alternatives"] || [], &match_to_alt/1)
    })
    |> then(fn item ->
      if authoritative, do: item, else: Map.put(item, "_matched_db_label", chosen["food_label"])
    end)
  end

  defp llm_fallback(identified, label, kind) do
    ctx = %{cuisine: identified["cuisine"], dish_role: identified["dish_role"]}

    case Mcp.Food.Identify.llm_macros_per_100g(label, kind, ctx) do
      {:ok, %{"per100g" => p, "model" => model}} ->
        caf =
          p["caffeine_per_100g"] ||
            case Caffeine.lookup_per_100g(label) do
              %{"caffeine_per_100g" => c} -> c
              _ -> nil
            end

        nutrients =
          repair_kcal(%{
            "kcal_per_100g" => p["kcal_per_100g"],
            "protein_per_100g" => p["protein_per_100g"],
            "carbs_per_100g" => p["carbs_per_100g"],
            "fat_per_100g" => p["fat_per_100g"],
            "sugar_per_100g" => p["sugar_per_100g"],
            "fiber_per_100g" => p["fiber_per_100g"],
            "sodium_per_100g" => p["sodium_per_100g"],
            "water_per_100g" => nil,
            "caffeine_per_100g" => caf,
            "alcohol_per_100g" => p["alcohol_per_100g"]
          })

        item =
          base_item(identified, kind)
          |> Map.merge(%{
            "nutrition_source" => "llm",
            "nutrition_source_ref" => "llm:#{model}",
            "nutrition_data_type" => nil,
            "nutrition_match_score" => 0,
            "nutrition_confidence" => "low",
            "nutrients_per_100g" => nutrients,
            "alternatives" => []
          })

        {:ok, item}

      {:error, reason} ->
        {:error, "No nutrition source found for \"#{label}\": #{reason}"}
    end
  end

  # The fields shared by every resolved item (before source-specific overrides).
  defp base_item(identified, kind) do
    %{
      "food_label" => identified["label"],
      "identity_source" => "llm",
      "identity_kind" => kind,
      "identity_confidence" => identified["identity_confidence"],
      "dish_role" => identified["dish_role"] || "unknown",
      "cuisine" => identified["cuisine"] || "other",
      "portion_g" => identified["portion_g"],
      "portion_desc" => identified["portion_desc"],
      "portion_source" => "llm",
      "portion_confidence" => identified["portion_confidence"]
    }
  end

  defp memory_to_resolved(mem, identified) do
    raw_nutrients = %{
      "kcal_per_100g" => mem["kcal_per_100g"],
      "protein_per_100g" => mem["protein_per_100g"],
      "carbs_per_100g" => mem["carbs_per_100g"],
      "fat_per_100g" => mem["fat_per_100g"],
      "sugar_per_100g" => mem["sugar_per_100g"],
      "fiber_per_100g" => mem["fiber_per_100g"],
      "sodium_per_100g" => mem["sodium_per_100g"],
      "water_per_100g" => mem["water_per_100g"],
      "caffeine_per_100g" => mem["caffeine_per_100g"],
      "alcohol_per_100g" => mem["alcohol_per_100g"]
    }

    {nutrients, nutrition_valid?} = NutrientBounds.sanitize_per_100g(raw_nutrients)

    {portion_g, portion_valid?} =
      case identified["portion_g"] do
        portion when not is_nil(portion) -> {portion, NutrientBounds.valid_portion?(portion)}
        nil -> bounded_memory_portion(mem["typical_portion_g"])
      end

    %{
      "food_label" => mem["food_label"] || identified["label"],
      "identity_source" => "llm",
      "identity_kind" => identified["identity_kind"],
      "identity_confidence" => identified["identity_confidence"],
      "dish_role" => identified["dish_role"] || "unknown",
      "cuisine" => identified["cuisine"] || "other",
      "portion_g" => portion_g,
      "portion_desc" => identified["portion_desc"] || mem["typical_portion_desc"],
      "portion_source" => "llm",
      "portion_confidence" =>
        if(portion_valid?, do: identified["portion_confidence"], else: "low"),
      "nutrition_source" => "manual",
      "nutrition_source_ref" => "memory:#{mem["normalized_label"]}",
      "nutrition_data_type" => "food-memory",
      "nutrition_match_score" => 1,
      "nutrition_confidence" =>
        if(nutrition_valid? and not kcal_incoherent(nutrients), do: "high", else: "low"),
      "nutrients_per_100g" => nutrients,
      "alternatives" => []
    }
  end

  defp bounded_memory_portion(nil), do: {nil, true}

  defp bounded_memory_portion(portion) do
    if NutrientBounds.valid_portion?(portion), do: {portion, true}, else: {nil, false}
  end

  # ── portion adjustments ─────────────────────────────────────────────────────

  defp sanitize_identified_portion(identified) do
    case identified["portion_g"] do
      nil ->
        identified

      portion ->
        if NutrientBounds.valid_portion?(portion) do
          identified
        else
          identified
          |> Map.put("portion_g", nil)
          |> Map.put("portion_confidence", "low")
        end
    end
  end

  @doc "Convert a volumetric portion (ml in portion_g) to mass via a density table."
  def density_adjust_grams(label, portion_g, portion_desc) do
    cond do
      not NutrientBounds.valid_portion?(portion_g) ->
        nil

      not volumetric?(portion_desc) ->
        portion_g

      true ->
        l = String.downcase(label || "")

        case Enum.find(@density_g_per_ml, fn {re, _density} -> Regex.match?(re, l) end) do
          {_regex, density} -> scale_portion(portion_g, density)
          nil -> portion_g
        end
    end
  end

  @doc "Inflate an uncertain portion by `factor` (conservative-high bias); trust confident portions as-is."
  def apply_safety_margin(portion_g, portion_confidence, factor) do
    cond do
      not NutrientBounds.valid_portion?(portion_g) -> nil
      portion_confidence == "high" -> portion_g
      not NutrientBounds.valid_density?(factor) -> portion_g
      factor <= 1 -> portion_g
      true -> scale_portion(portion_g, factor)
    end
  end

  @doc "Whether a portion description states a volume (ml/cl/l)."
  def volumetric?(desc) when is_binary(desc),
    do: Regex.match?(~r/\b\d[\d.,]*\s*(ml|cl|l|liter|litre)\b/i, desc)

  def volumetric?(_), do: false

  @doc "Resolve a serving-shaped portion (\"1 can\") to grams via a branded serving weight."
  def apply_serving_size(portion_g, portion_desc, serving_g) do
    cond do
      not NutrientBounds.valid_serving?(serving_g) ->
        nil

      (m = Regex.run(@serving_desc_re, portion_desc || "")) != nil ->
        n = parse_count(Enum.at(m, 1))

        case scale_portion(serving_g, n) do
          scaled when is_number(scaled) ->
            %{"portion_g" => scaled, "portion_confidence" => "high"}

          nil ->
            nil
        end

      true ->
        serving_fill(portion_g, serving_g)
    end
  end

  defp serving_fill(nil, serving_g),
    do: %{"portion_g" => rounded_portion(serving_g), "portion_confidence" => "medium"}

  defp serving_fill(_portion_g, _serving_g), do: nil

  defp scale_portion(portion, factor) when is_number(factor) and factor > 0 do
    if NutrientBounds.valid_portion?(portion) and
         factor <= NutrientBounds.portion_max() / portion do
      scaled = rounded_portion(portion * factor)
      if NutrientBounds.valid_portion?(scaled), do: scaled
    end
  end

  defp scale_portion(_portion, _factor), do: nil

  defp rounded_portion(value) when value < 1, do: Float.round(value * 1.0, 3)
  defp rounded_portion(value), do: round(value)

  # An absent count ("a can", "1 serving" with no leading number) means one serving.
  defp parse_count(nil), do: 1
  defp parse_count(""), do: 1

  defp parse_count(s) do
    case s |> String.replace(",", ".") |> Float.parse() do
      {n, _} -> n
      :error -> nil
    end
  end

  # ── Atwater kcal-coherence ──────────────────────────────────────────────────

  @doc "kcal ≈ 4·protein + 4·carbs + 9·fat + 7·alcohol, or nil if a macro is missing."
  def atwater_kcal(n) do
    p = n["protein_per_100g"]
    c = n["carbs_per_100g"]
    f = n["fat_per_100g"]

    if not Enum.all?(
         [
           {"protein_per_100g", p},
           {"carbs_per_100g", c},
           {"fat_per_100g", f}
         ],
         fn {field, value} -> NutrientBounds.valid_per_100g?(field, value) end
       ) or
         not NutrientBounds.valid_optional_per_100g?(
           "alcohol_per_100g",
           n["alcohol_per_100g"]
         ),
       do: nil,
       else: 4 * p + 4 * c + 9 * f + 7 * (n["alcohol_per_100g"] || 0)
  end

  @doc "Bound nutrient-implied kcal while accommodating common fiber conventions."
  def energy_bounds(n) do
    protein = n["protein_per_100g"]
    carbs = n["carbs_per_100g"]
    fat = n["fat_per_100g"]
    fiber = n["fiber_per_100g"]
    alcohol = n["alcohol_per_100g"]

    if not valid_energy_vector?(n) do
      nil
    else
      # Alcohol and fiber are optional measurements, not implicit zeros. Bound
      # unknown carrier energy by the remaining mass on a 100g basis (including
      # the same 5g rounding tolerance used by verifier-vector validation).
      # When both are unknown the shared mass is allocated once to alcohol, the
      # higher-energy carrier; it must never be double-counted.
      base =
        4 * (protein || 0) + 4 * (carbs || 0) + 9 * (fat || 0) +
          if(is_number(alcohol), do: 7 * alcohol, else: 0)

      reducible_carbs =
        if is_number(fiber),
          do: min(fiber, carbs || 0),
          else: carbs || 0

      minimum = max(0, base - 4 * reducible_carbs)
      core_complete? = Enum.all?([protein, carbs, fat], &is_number/1)

      remaining_mass = max(@max_accounted_mass_per_100g - accounted_mass(n), 0)

      unknown_carrier_energy =
        cond do
          is_nil(alcohol) -> 7 * remaining_mass
          is_nil(fiber) -> 2 * remaining_mass
          true -> 0
        end

      maximum =
        if core_complete?,
          do: base + if(is_number(fiber), do: 2 * fiber, else: 0) + unknown_carrier_energy,
          else: nil

      {minimum, maximum}
    end
  end

  @doc false
  def max_accounted_mass_per_100g, do: @max_accounted_mass_per_100g

  @doc false
  def accounted_mass(n) do
    mass_fields =
      ~w(protein_per_100g carbs_per_100g fat_per_100g sugar_per_100g fiber_per_100g sodium_per_100g water_per_100g caffeine_per_100g alcohol_per_100g)

    if Enum.all?(mass_fields, fn field ->
         NutrientBounds.valid_optional_per_100g?(field, n[field])
       end) do
      carbs = n["carbs_per_100g"] || 0
      sugar = n["sugar_per_100g"] || 0
      fiber = n["fiber_per_100g"] || 0

      (n["protein_per_100g"] || 0) + (n["fat_per_100g"] || 0) +
        (n["water_per_100g"] || 0) + (n["alcohol_per_100g"] || 0) +
        max(carbs, sugar + fiber) + (n["sodium_per_100g"] || 0) / 1_000 +
        (n["caffeine_per_100g"] || 0) / 1_000
    else
      @max_accounted_mass_per_100g + 1
    end
  end

  @doc "Whether stated and macro-implied energy differ materially in either direction."
  def kcal_incoherent(n) do
    kcal = n["kcal_per_100g"]

    cond do
      not NutrientBounds.valid_optional_per_100g?("kcal_per_100g", kcal) ->
        true

      invalid_present_per_100g_field?(n) ->
        true

      accounted_mass(n) > @max_accounted_mass_per_100g ->
        true

      true ->
        kcal_incoherent_with_valid_fields(n, kcal)
    end
  end

  defp kcal_incoherent_with_valid_fields(n, kcal) do
    case energy_bounds(n) do
      nil ->
        false

      {_minimum, _maximum} when kcal == nil ->
        false

      {minimum, _maximum} when kcal < minimum ->
        material_energy_difference?(kcal, minimum)

      {_minimum, maximum} when is_number(maximum) and kcal > maximum ->
        material_energy_difference?(kcal, maximum)

      _ ->
        false
    end
  end

  defp valid_energy_vector?(n) do
    Enum.all?(~w(protein_per_100g carbs_per_100g fat_per_100g), fn field ->
      NutrientBounds.valid_optional_per_100g?(field, n[field])
    end) and
      Enum.all?(~w(fiber_per_100g alcohol_per_100g), fn field ->
        NutrientBounds.valid_optional_per_100g?(field, n[field])
      end) and accounted_mass(n) <= @max_accounted_mass_per_100g
  end

  defp invalid_present_per_100g_field?(n) do
    Enum.any?(@per_100g_fields, fn field ->
      not NutrientBounds.valid_optional_per_100g?(field, n[field])
    end)
  end

  @doc "Replace an incoherent kcal with the Atwater estimate (LLM output only)."
  def repair_kcal(n) do
    kcal = n["kcal_per_100g"]

    case energy_bounds(n) do
      {minimum, maximum} ->
        cond do
          is_number(kcal) and kcal < minimum and material_energy_difference?(kcal, minimum) ->
            Map.put(n, "kcal_per_100g", round(minimum))

          is_number(kcal) and is_number(maximum) and kcal > maximum and
              material_energy_difference?(kcal, maximum) ->
            Map.put(n, "kcal_per_100g", round(maximum))

          true ->
            n
        end

      nil ->
        n
    end
  end

  # ── nutrition-label → per-100g ──────────────────────────────────────────────

  @doc "Normalize a stated/printed nutrition panel to per-100g, or nil if unusable."
  def label_to_per_100g(label, portion_g, volume_density \\ nil) do
    with true <- complete_label?(label),
         factor when is_number(factor) <- stated_basis_factor(label, portion_g, volume_density),
         %{} = stated <- stated_nutrients_to_per_100g(label, portion_g, volume_density),
         true <- complete_label_normalized?(label, stated) do
      @per_100g_fields
      |> Map.new(fn field ->
        # Preserve the established complete-label contract: a panel with kcal
        # and at least one energy macro is authoritative, and absent core macros
        # are represented as zero. Sparse claims that do not meet that threshold
        # use the field-by-field overlay path and are never zero-filled.
        value = Map.get(stated, field)

        {field,
         if(field in ~w(protein_per_100g carbs_per_100g fat_per_100g),
           do: value || 0,
           else: value
         )}
      end)
    else
      _ -> nil
    end
  end

  defp complete_label_normalized?(label, normalized) do
    Enum.all?(@stated_nutrient_fields, fn {input_field, output_field} ->
      is_nil(label[input_field]) or Map.has_key?(normalized, output_field)
    end)
  end

  @doc "Normalize only explicitly stated nutrient fields to per-100g; zero remains present."
  def stated_nutrients_to_per_100g(label, portion_g, volume_density \\ nil)

  def stated_nutrients_to_per_100g(label, portion_g, volume_density) when is_map(label) do
    basis = label["basis"] || "per_100g"

    provided =
      @stated_nutrient_fields
      |> Enum.filter(fn {input_key, _output_key} ->
        NutrientBounds.valid_stated?(input_key, label[input_key], basis)
      end)

    factor = stated_basis_factor(label, portion_g, volume_density)

    cond do
      not MapSet.member?(@label_min_confidence, label["confidence"]) ->
        nil

      provided == [] ->
        nil

      factor == nil ->
        provided
        |> Enum.filter(fn {input_key, _output_key} -> label[input_key] == 0 end)
        |> case do
          [] -> nil
          zero_fields -> Map.new(zero_fields, fn {_input_key, output_key} -> {output_key, 0} end)
        end

      true ->
        provided
        |> Enum.reduce(%{}, fn {input_key, output_key}, acc ->
          normalized = label[input_key] * factor

          if NutrientBounds.valid_per_100g?(output_key, normalized),
            do: Map.put(acc, output_key, normalized),
            else: acc
        end)
        |> case do
          empty when map_size(empty) == 0 -> nil
          normalized -> normalized
        end
    end
  end

  def stated_nutrients_to_per_100g(_label, _portion_g, _volume_density), do: nil

  defp stated_basis_factor(%{"basis" => "total"}, portion_g, _volume_density),
    do: if(NutrientBounds.valid_portion?(portion_g), do: 100 / portion_g)

  defp stated_basis_factor(%{"basis" => "per_serving"} = label, _portion_g, density) do
    with serving when is_number(serving) <- label["serving_g"],
         true <- NutrientBounds.valid_serving?(serving),
         unit_factor when is_number(unit_factor) <- basis_unit_factor(label, density) do
      100 / serving * unit_factor
    else
      _ -> nil
    end
  end

  defp stated_basis_factor(label, _portion_g, density), do: basis_unit_factor(label, density)

  defp basis_unit_factor(%{"basis_unit" => "volume"}, density)
       when is_number(density) do
    if NutrientBounds.valid_density?(density), do: 1 / density
  end

  defp basis_unit_factor(%{"basis_unit" => "volume"}, _density), do: nil
  defp basis_unit_factor(_label, _density), do: 1

  @doc "Overlay valid user-stated nutrients on a resolved item, field by field."
  def apply_stated_nutrients(%{"nutrition_source" => "label"} = item, identified) do
    # Keep the established kcal-plus-one-macro label contract authoritative when
    # the omitted carriers make an Atwater comparison incomplete. When the owner
    # supplied all core energy fields, however, a contradiction is observable in
    # the stated panel itself: preserve every value but require review.
    item =
      if fully_stated_core_panel?(identified["nutrition_label"]),
        do: flag_stated_incoherence(item, {:complete_panel, identified["nutrition_label"]}),
        else: item

    item
    |> flag_invalid_stated_claim(identified["nutrition_label"])
    |> attach_stated_nutrient_provenance(identified)
  end

  def apply_stated_nutrients(item, identified) when is_map(item) and is_map(identified) do
    # A total claim describes the consumed amount, so normalize it against the
    # final resolved portion. Density, safety-margin, or serving-size adjustments
    # must not make the resulting consumed value drift away from the stated total.
    stated =
      stated_nutrients_to_per_100g(
        identified["nutrition_label"],
        item["portion_g"],
        item["_volume_density_g_per_ml"]
      )

    item =
      case stated do
        %{} = stated ->
          item
          |> Map.update("nutrients_per_100g", stated, fn nutrients ->
            Map.merge(nutrients || %{}, stated)
          end)
          |> flag_stated_incoherence()

        nil ->
          item
      end

    item
    |> flag_invalid_stated_claim(identified["nutrition_label"])
    |> flag_dropped_stated_fields(identified["nutrition_label"], stated)
    |> attach_stated_nutrient_provenance(identified, stated)
  end

  defp flag_invalid_stated_claim(item, label) when is_map(label) do
    if (label["_invalid_fields"] || []) != [] or label["_invalid_serving"] do
      Map.put(item, "nutrition_confidence", "low")
    else
      item
    end
  end

  defp flag_invalid_stated_claim(item, _label), do: item

  defp flag_dropped_stated_fields(item, label, stated) when is_map(label) do
    basis = label["basis"] || "per_100g"

    dropped? =
      Enum.any?(@stated_nutrient_fields, fn {input_field, output_field} ->
        NutrientBounds.valid_stated?(input_field, label[input_field], basis) and
          not (is_map(stated) and Map.has_key?(stated, output_field))
      end)

    if dropped?, do: Map.put(item, "nutrition_confidence", "low"), else: item
  end

  defp flag_dropped_stated_fields(item, _label, _stated), do: item

  defp attach_stated_nutrient_provenance(item, identified, stated \\ nil) do
    label = identified["nutrition_label"]

    normalized =
      stated ||
        stated_nutrients_to_per_100g(
          label,
          item["portion_g"],
          item["_volume_density_g_per_ml"]
        ) || %{}

    case StatedNutrientProvenance.from_label(
           label,
           normalized,
           item["_volume_density_g_per_ml"]
         ) do
      %{} = provenance -> Map.put(item, "stated_nutrient_provenance", provenance)
      nil -> item
    end
  end

  defp complete_label?(label) when is_map(label) do
    basis = label["basis"] || "per_100g"

    (label["_invalid_fields"] || []) == [] and label["_invalid_serving"] != true and
      NutrientBounds.valid_stated?("kcal", label["kcal"], basis) and
      Enum.any?(~w(protein_g carbs_g fat_g), fn field ->
        NutrientBounds.valid_stated?(field, label[field], basis)
      end) and
      Enum.all?(@stated_nutrient_fields, fn {field, _output} ->
        is_nil(label[field]) or NutrientBounds.valid_stated?(field, label[field], basis)
      end) and
      (basis != "per_serving" or NutrientBounds.valid_serving?(label["serving_g"]))
  end

  defp complete_label?(_), do: false

  defp fully_stated_core_panel?(label) when is_map(label) do
    basis = label["basis"] || "per_100g"

    Enum.all?(~w(kcal protein_g carbs_g fat_g), fn field ->
      NutrientBounds.valid_stated?(field, label[field], basis)
    end)
  end

  defp fully_stated_core_panel?(_), do: false

  defp flag_stated_incoherence(item, mode \\ :incomplete_allowed) do
    nutrients = item["nutrients_per_100g"] || %{}

    incoherent? =
      case mode do
        {:complete_panel, label} ->
          complete_panel_incoherent?(nutrients, label)

        :incomplete_allowed ->
          kcal_incoherent(nutrients)
      end

    if incoherent? do
      Map.put(item, "nutrition_confidence", "low")
    else
      item
    end
  end

  defp material_energy_difference?(kcal, implied) do
    abs(kcal - implied) > 20 and
      abs(kcal - implied) / max(max(kcal, implied), 1) > 0.25
  end

  defp drop_resolution_context(item) do
    Map.drop(item, [
      "_normalized_portion_g",
      "_normalized_portion_desc",
      "_normalized_portion_source",
      "_normalized_portion_confidence",
      "_volume_density_g_per_ml"
    ])
  end

  # Unknown positive carriers (notably alcohol, fiber conventions, or unmodelled
  # polyols) can explain stated kcal above the known macros, so that direction is
  # reviewable only when every supported energy carrier is explicitly supplied.
  # They cannot explain known nutrient energy already exceeding stated kcal.
  defp complete_panel_incoherent?(nutrients, label) do
    kcal = nutrients["kcal_per_100g"]
    bounds = energy_bounds(nutrients)

    if is_number(kcal) and is_tuple(bounds) do
      {minimum, maximum} = bounds

      all_supported_carriers_known? =
        is_number(label["fiber_g"]) and is_number(label["alcohol_g"])

      cond do
        kcal < minimum ->
          material_energy_difference?(kcal, minimum)

        kcal > maximum and all_supported_carriers_known? ->
          material_energy_difference?(kcal, maximum)

        true ->
          false
      end
    else
      false
    end
  end

  # ── gates + helpers ─────────────────────────────────────────────────────────

  defp confidence_from_score(score) do
    cond do
      score >= @high_threshold -> "high"
      score >= @match_threshold -> "medium"
      true -> "low"
    end
  end

  @doc "Whether the DB row shares ≥1 non-adjective content token with the identifier label."
  def is_plausible_match(identified_label, db_label) do
    id_tokens = content_tokens(identified_label)

    if id_tokens == [] do
      true
    else
      db_tokens = MapSet.new(content_tokens(db_label))
      Enum.any?(id_tokens, &MapSet.member?(db_tokens, &1))
    end
  end

  defp content_tokens(s) do
    (s || "")
    |> String.downcase()
    |> String.split(~r/\W+/, trim: true)
    |> Enum.map(&stem_for_check/1)
    |> Enum.filter(&(String.length(&1) > 1 and not MapSet.member?(@generic_adjectives, &1)))
  end

  defp stem_for_check(w) do
    cond do
      String.length(w) > 4 and String.ends_with?(w, "ies") -> String.slice(w, 0..-4//1) <> "i"
      String.length(w) > 3 and String.ends_with?(w, "y") -> String.slice(w, 0..-2//1) <> "i"
      String.length(w) > 4 and String.ends_with?(w, "es") -> String.slice(w, 0..-3//1)
      String.length(w) > 3 and String.ends_with?(w, "s") -> String.slice(w, 0..-2//1)
      true -> w
    end
  end

  defp patch_caffeine(nutriments, identified_label, db_label) do
    if nutriments["caffeine_per_100g"] == nil do
      case Caffeine.lookup_per_100g(identified_label) || Caffeine.lookup_per_100g(db_label) do
        %{"caffeine_per_100g" => c} -> Map.put(nutriments, "caffeine_per_100g", c)
        _ -> nutriments
      end
    else
      nutriments
    end
  end

  defp match_to_alt(m) do
    brand_suffix = if m["brand"], do: " (#{m["brand"]})", else: ""

    %{
      "source" => m["source"],
      "source_ref" => m["source_ref"],
      "data_type" => m["data_type"],
      "food_label" => "#{m["food_label"]}#{brand_suffix}",
      "score" => m["_alt_score"] || 0
    }
  end

  # ── consumed totals ─────────────────────────────────────────────────────────

  @doc "Scale per-100g nutrients to the consumed portion. nil portion → all-nil map."
  def consumed_from_per_100g(_per100g, nil) do
    Map.new(
      ~w(kcal protein_g carbs_g fat_g sugar_g fiber_g sodium_mg water_ml caffeine_mg alcohol_g),
      &{&1, nil}
    )
  end

  def consumed_from_per_100g(per100g, portion_g) do
    if NutrientBounds.valid_portion?(portion_g) do
      s = fn key ->
        case NutrientBounds.scale_per_100g(key, per100g[key], portion_g) do
          {:ok, scaled} -> round1(scaled)
          :error -> nil
        end
      end

      %{
        "kcal" => s.("kcal_per_100g"),
        "protein_g" => s.("protein_per_100g"),
        "carbs_g" => s.("carbs_per_100g"),
        "fat_g" => s.("fat_per_100g"),
        "sugar_g" => s.("sugar_per_100g"),
        "fiber_g" => s.("fiber_per_100g"),
        "sodium_mg" => s.("sodium_per_100g"),
        "water_ml" => s.("water_per_100g"),
        "caffeine_mg" => s.("caffeine_per_100g"),
        "alcohol_g" => s.("alcohol_per_100g")
      }
    else
      consumed_from_per_100g(per100g, nil)
    end
  end

  defp round1(v), do: Float.round(v * 1.0, 1)

  defp safety_factor, do: Application.get_env(:mcp, :portion_safety_factor, 1.0)
end
