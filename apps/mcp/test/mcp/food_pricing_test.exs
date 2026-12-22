defmodule Mcp.FoodPricingTest do
  use ExUnit.Case, async: false

  alias Mcp.Food.{Caffeine, Ciqual, Identify, Lookup, Memory}
  alias Mcp.Repos.Food, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  # ── caffeine table ───────────────────────────────────────────────────────────

  test "caffeine lookup: specificity + decaf gate + lookbehind + zeros" do
    assert %{"caffeine_per_100g" => 212} = Caffeine.lookup_per_100g("a double espresso")
    # decaf gates everything coffee/tea
    assert %{"caffeine_per_100g" => 2} = Caffeine.lookup_per_100g("decaf espresso")
    assert %{"caffeine_per_100g" => 55} = Caffeine.lookup_per_100g("cappuccino")
    # "matcha latte" must NOT hit the generic latte rule (negative lookbehind)
    assert %{"match_label" => "matcha latte"} = Caffeine.lookup_per_100g("matcha latte")
    # herbal tea is an explicit zero, not the generic "tea" 20
    assert %{"caffeine_per_100g" => 0} = Caffeine.lookup_per_100g("chamomile tea")
    assert Caffeine.lookup_per_100g("grilled salmon") == nil
  end

  # ── memory ───────────────────────────────────────────────────────────────────

  test "memory normalize + exact-match get" do
    assert Memory.normalize_label("Grilled  Chicken-Breast!!") == "grilled chicken breast"

    Repo.query!(
      "INSERT INTO food_memory (normalized_label, food_label, kcal_per_100g, protein_per_100g, hit_count, last_confirmed_at, created_at) VALUES (?, ?, ?, ?, 1, 0, 0)",
      ["mom s lasagna", "Mom's Lasagna", 180.0, 9.0]
    )

    assert %{"food_label" => "Mom's Lasagna", "kcal_per_100g" => 180.0} =
             Memory.get("Mom's Lasagna!")

    assert Memory.get("unrelated food") == nil
  end

  # ── CIQUAL ───────────────────────────────────────────────────────────────────

  test "ciqual direct-lookup map resolves a staple name to its alim_code" do
    Repo.query!(
      "INSERT INTO ciqual_foods (alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, ingested_at) VALUES (?, ?, ?, ?, ?, ?, ?, 0)",
      [9811, "Dried pasta, cooked, unsalted", "cereal products", 158.0, 5.8, 30.0, 0.9]
    )

    r = Ciqual.search(["spaghetti"])
    assert r["chosen"]["source_ref"] == "ciqual:9811"
    assert r["match_score"] == 1
  end

  test "ciqual row_to_match gates on kcal; similarity favors head noun" do
    assert Ciqual.row_to_match(%{"alim_code" => 1, "food_label" => "X", "kcal_per_100g" => nil}) ==
             nil

    assert Ciqual.similarity_score("Spaghetti, cooked", "spaghetti") > 0.5
    assert Ciqual.search([""])["chosen"] == nil
  end

  # ── portion adjustments ──────────────────────────────────────────────────────

  test "density adjust converts volumetric oil/honey to mass; leaves non-volumetric" do
    assert Lookup.density_adjust_grams("Olive oil", 15, "15ml") == 14
    assert Lookup.density_adjust_grams("Honey", 20, "20ml") == 28
    assert Lookup.density_adjust_grams("Olive oil", 15, "1 tbsp") == 15
    # unknown liquid → water density (no change)
    assert Lookup.density_adjust_grams("Mystery drink", 100, "100ml") == 100
  end

  test "safety margin inflates only uncertain portions" do
    assert Lookup.apply_safety_margin(100, "medium", 1.0) == 100
    assert Lookup.apply_safety_margin(100, "medium", 1.1) == 110
    assert Lookup.apply_safety_margin(100, "high", 1.1) == 100
    assert Lookup.apply_safety_margin(nil, "low", 1.1) == nil
  end

  test "serving size resolves count/single-serving descriptions" do
    assert %{"portion_g" => 330, "portion_confidence" => "high"} =
             Lookup.apply_serving_size(nil, "1 can", 330)

    assert %{"portion_g" => 100, "portion_confidence" => "high"} =
             Lookup.apply_serving_size(nil, "2 bars", 50)

    assert %{"portion_g" => 40, "portion_confidence" => "medium"} =
             Lookup.apply_serving_size(nil, nil, 40)

    assert Lookup.apply_serving_size(200, "a plate", 40) == nil
    assert Lookup.apply_serving_size(200, "1 can", 0) == nil
  end

  # ── Atwater coherence ────────────────────────────────────────────────────────

  test "atwater coherence flags and repairs discrepancies in either direction" do
    coherent = %{
      "protein_per_100g" => 10,
      "carbs_per_100g" => 20,
      "fat_per_100g" => 5,
      "kcal_per_100g" => 165,
      "alcohol_per_100g" => nil
    }

    refute Lookup.kcal_incoherent(coherent)

    inflated =
      coherent
      |> Map.merge(%{
        "kcal_per_100g" => 300,
        "fiber_per_100g" => 0,
        "alcohol_per_100g" => 0
      })

    assert Lookup.kcal_incoherent(inflated)
    assert Lookup.repair_kcal(inflated)["kcal_per_100g"] == 165

    # Energy-bearing nutrients can also make the stated kcal impossibly low.
    understated = %{coherent | "kcal_per_100g" => 80, "alcohol_per_100g" => 20}
    assert Lookup.kcal_incoherent(understated)
    assert Lookup.repair_kcal(understated)["kcal_per_100g"] == 225

    # Missing core macros keep the upper bound open, but every known carrier
    # still contributes to the impossible-below lower bound.
    incomplete_alcohol = %{
      "kcal_per_100g" => 60,
      "protein_per_100g" => nil,
      "carbs_per_100g" => nil,
      "fat_per_100g" => nil,
      "alcohol_per_100g" => 32.9
    }

    assert Lookup.kcal_incoherent(incomplete_alcohol)
    assert Lookup.repair_kcal(incomplete_alcohol)["kcal_per_100g"] == 230

    refute Lookup.kcal_incoherent(%{incomplete_alcohol | "kcal_per_100g" => 300})

    # Near-zero known macros plus real kcal remains incomplete rather than
    # contradictory when alcohol/sugar-alcohol is absent from the record.
    refute Lookup.kcal_incoherent(%{
             "protein_per_100g" => 0,
             "carbs_per_100g" => 0,
             "fat_per_100g" => 0,
             "kcal_per_100g" => 60
           })

    high_fiber = %{
      "protein_per_100g" => 0,
      "carbs_per_100g" => 50,
      "fat_per_100g" => 0,
      "fiber_per_100g" => 50,
      "alcohol_per_100g" => 0,
      "kcal_per_100g" => 100
    }

    refute Lookup.kcal_incoherent(high_fiber)
    assert Lookup.repair_kcal(high_fiber) == high_fiber
  end

  # ── label → per-100g ─────────────────────────────────────────────────────────

  test "label_to_per_100g preserves the established kcal-plus-one-macro authority threshold" do
    per100 = %{
      "basis" => "per_100g",
      "confidence" => "high",
      "serving_g" => nil,
      "kcal" => 520,
      "protein_g" => 8,
      "carbs_g" => 60,
      "fat_g" => 28,
      "sugar_g" => nil,
      "fiber_g" => nil,
      "sodium_mg" => nil
    }

    assert Lookup.label_to_per_100g(per100, nil)["kcal_per_100g"] == 520.0

    # 'total' basis scales by the consumed portion
    total = %{
      "basis" => "total",
      "confidence" => "high",
      "serving_g" => nil,
      "kcal" => 600,
      "protein_g" => 30,
      "carbs_g" => 60,
      "fat_g" => 20,
      "sugar_g" => nil,
      "fiber_g" => nil,
      "sodium_mg" => nil
    }

    assert Lookup.label_to_per_100g(total, 200)["kcal_per_100g"] == 300.0

    assert Lookup.label_to_per_100g(%{per100 | "confidence" => "low"}, nil) == nil

    assert Lookup.label_to_per_100g(%{per100 | "basis" => "per_serving", "serving_g" => nil}, nil) ==
             nil

    assert Lookup.label_to_per_100g(%{per100 | "protein_g" => -5}, nil) == nil

    legacy_panel = %{per100 | "carbs_g" => nil, "fat_g" => nil}
    legacy_per100 = Lookup.label_to_per_100g(legacy_panel, nil)
    assert legacy_per100["kcal_per_100g"] == 520.0
    assert legacy_per100["protein_per_100g"] == 8.0
    assert legacy_per100["carbs_per_100g"] == 0
    assert legacy_per100["fat_per_100g"] == 0

    assert Lookup.label_to_per_100g(%{legacy_panel | "protein_g" => nil}, nil) == nil
  end

  test "partial stated nutrients preserve zero and scale only supplied fields" do
    zero = %{
      "basis" => "per_100g",
      "confidence" => "high",
      "serving_g" => nil,
      "alcohol_g" => 0
    }

    assert Lookup.stated_nutrients_to_per_100g(zero, 200) == %{
             "alcohol_per_100g" => 0.0
           }

    refute Map.has_key?(Lookup.stated_nutrients_to_per_100g(zero, 200), "caffeine_per_100g")

    mixed_validity = %{
      "basis" => "per_100g",
      "confidence" => "high",
      "alcohol_g" => 0,
      "caffeine_mg" => -1
    }

    assert Lookup.stated_nutrients_to_per_100g(mixed_validity, nil) == %{
             "alcohol_per_100g" => 0
           }

    per_serving = %{
      "basis" => "per_serving",
      "confidence" => "medium",
      "serving_g" => 40,
      "caffeine_mg" => 32
    }

    assert Lookup.stated_nutrients_to_per_100g(per_serving, nil) == %{
             "caffeine_per_100g" => 80.0
           }

    volume = %{
      "basis" => "per_100g",
      "basis_unit" => "volume",
      "confidence" => "high",
      "alcohol_g" => 40
    }

    volume_per_100g = Lookup.stated_nutrients_to_per_100g(volume, 158, 0.79)
    assert_in_delta volume_per_100g["alcohol_per_100g"], 40 / 0.79, 1.0e-12

    assert Lookup.consumed_from_per_100g(volume_per_100g, 158)["alcohol_g"] == 80.0

    assert Lookup.stated_nutrients_to_per_100g(%{volume | "alcohol_g" => 0}, nil, nil) == %{
             "alcohol_per_100g" => 0
           }

    refute Lookup.label_to_per_100g(
             Map.merge(volume, %{
               "kcal" => 100,
               "protein_g" => 1,
               "carbs_g" => 1,
               "fat_g" => 1
             }),
             nil,
             nil
           )

    small_total = %{
      "basis" => "total",
      "confidence" => "high",
      "alcohol_g" => 0.1
    }

    assert_in_delta Lookup.stated_nutrients_to_per_100g(small_total, 250)["alcohol_per_100g"],
                    0.04,
                    1.0e-12
  end

  # ── plausibility gate ────────────────────────────────────────────────────────

  test "plausibility gate rejects adjective-only overlap, accepts content overlap" do
    refute Lookup.is_plausible_match("Fresh raspberries", "Fresh egg pasta, raw")

    assert Lookup.is_plausible_match(
             "Raspberry jam",
             "Raspberry Preserves made with Fresh Raspberries"
           )
  end

  # ── consumed ─────────────────────────────────────────────────────────────────

  test "consumed scales per-100g by portion; nil portion → all nil" do
    c = Lookup.consumed_from_per_100g(%{"kcal_per_100g" => 100, "protein_per_100g" => 8}, 200)
    assert c["kcal"] == 200.0
    assert c["protein_g"] == 16.0
    assert Lookup.consumed_from_per_100g(%{"kcal_per_100g" => 100}, nil)["kcal"] == nil
  end

  # ── resolve_item short-circuits (no network) ─────────────────────────────────

  test "resolve_item: stated nutrition label short-circuits to a 'label' source" do
    identified = %{
      "label" => "Protein bar",
      "identity_kind" => "branded",
      "identity_confidence" => "high",
      "portion_g" => 60,
      "portion_desc" => "1 bar",
      "portion_confidence" => "high",
      "suggested_search_terms" => [],
      "barcode_hint" => nil,
      "nutrition_label" => %{
        "basis" => "per_100g",
        "confidence" => "high",
        "serving_g" => nil,
        "kcal" => 350,
        "protein_g" => 20,
        "carbs_g" => 40,
        "fat_g" => 12,
        "sugar_g" => nil,
        "fiber_g" => nil,
        "sodium_mg" => nil
      },
      "dish_role" => "snack",
      "cuisine" => "other"
    }

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["nutrition_source"] == "label"
    assert item["nutrition_match_score"] == 1
    assert item["nutrients_per_100g"]["kcal_per_100g"] == 350.0
  end

  test "a protein-only claim overlays a confirmed memory instead of zero-filling" do
    Repo.query!(
      "INSERT INTO food_memory (normalized_label, food_label, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, hit_count, last_confirmed_at, created_at) VALUES (?, ?, ?, ?, ?, ?, 1, 0, 0)",
      ["protein bowl", "Protein Bowl", 200.0, 12.0, 25.0, 6.0]
    )

    identified = %{
      "label" => "Protein Bowl",
      "identity_kind" => "homemade",
      "identity_confidence" => "high",
      "portion_g" => 200,
      "portion_desc" => "1 bowl",
      "portion_confidence" => "high",
      "barcode_hint" => nil,
      "nutrition_label" => %{
        "basis" => "total",
        "confidence" => "high",
        "protein_g" => 30
      },
      "dish_role" => "main",
      "cuisine" => "other"
    }

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["nutrition_source"] == "manual"
    assert item["nutrients_per_100g"]["kcal_per_100g"] == 200.0
    assert item["nutrients_per_100g"]["protein_per_100g"] == 15.0
    assert item["nutrients_per_100g"]["carbs_per_100g"] == 25.0
    assert item["nutrients_per_100g"]["fat_per_100g"] == 6.0
  end

  test "a stated energy-bearing nutrient can lower confidence after overlay" do
    Repo.query!(
      "INSERT INTO food_memory (normalized_label, food_label, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, hit_count, last_confirmed_at, created_at) VALUES (?, ?, ?, ?, ?, ?, 1, 0, 0)",
      ["mixed drink", "Mixed Drink", 50.0, 0.0, 10.0, 0.0]
    )

    identified = %{
      "label" => "Mixed Drink",
      "identity_kind" => "liquid",
      "identity_confidence" => "high",
      "portion_g" => 100,
      "portion_confidence" => "high",
      "barcode_hint" => nil,
      "nutrition_label" => %{
        "basis" => "per_100g",
        "confidence" => "high",
        "alcohol_g" => 20
      }
    }

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["nutrients_per_100g"]["alcohol_per_100g"] == 20
    assert item["nutrition_confidence"] == "low"
  end

  test "resolve_item: a confirmed food-memory mapping short-circuits to 'manual'" do
    Repo.query!(
      "INSERT INTO food_memory (normalized_label, food_label, kcal_per_100g, protein_per_100g, hit_count, last_confirmed_at, created_at) VALUES (?, ?, ?, ?, 3, 0, 0)",
      ["my smoothie", "My Smoothie", 70.0, 2.0]
    )

    identified = %{
      "label" => "My Smoothie",
      "identity_kind" => "liquid",
      "identity_confidence" => "high",
      "portion_g" => 250,
      "portion_desc" => "1 glass",
      "portion_confidence" => "medium",
      "suggested_search_terms" => [],
      "barcode_hint" => nil,
      "nutrition_label" => nil,
      "dish_role" => "drink",
      "cuisine" => "other"
    }

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["nutrition_source"] == "manual"
    assert item["nutrition_source_ref"] == "memory:my smoothie"
    assert item["nutrients_per_100g"]["kcal_per_100g"] == 70.0
  end

  test "a total stated nutrient remains exact after a portion safety adjustment" do
    Application.put_env(:mcp, :portion_safety_factor, 1.2)
    on_exit(fn -> Application.delete_env(:mcp, :portion_safety_factor) end)

    Repo.query!(
      "INSERT INTO food_memory (normalized_label, food_label, kcal_per_100g, protein_per_100g, hit_count, last_confirmed_at, created_at) VALUES (?, ?, ?, ?, 1, 0, 0)",
      ["my drink", "My Drink", 40.0, 0.0]
    )

    identified = %{
      "label" => "My Drink",
      "identity_kind" => "liquid",
      "identity_confidence" => "high",
      "portion_g" => 200,
      "portion_desc" => "1 glass",
      "portion_confidence" => "medium",
      "barcode_hint" => nil,
      "nutrition_label" => %{
        "basis" => "total",
        "confidence" => "high",
        "caffeine_mg" => 48
      },
      "dish_role" => "drink",
      "cuisine" => "other"
    }

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["portion_g"] == 240
    assert item["nutrients_per_100g"]["caffeine_per_100g"] == 20.0

    consumed = Lookup.consumed_from_per_100g(item["nutrients_per_100g"], item["portion_g"])
    assert consumed["caffeine_mg"] == 48.0
  end

  # ── identify parsing (pure) ──────────────────────────────────────────────────

  test "parse_nutrition_label coerces, defaults basis, drops empty panels" do
    p =
      Identify.parse_nutrition_label(%{"kcal" => "520", "protein_g" => 8, "confidence" => "high"})

    assert p["kcal"] == 520.0
    assert p["basis"] == "per_100g"
    assert p["basis_unit"] == "mass"

    volume =
      Identify.parse_nutrition_label(%{
        "basis" => "per_serving",
        "basis_unit" => "volume",
        "serving_g" => 50,
        "alcohol_g" => 20,
        "confidence" => "high"
      })

    assert volume["basis_unit"] == "volume"

    partial =
      Identify.parse_nutrition_label(%{
        "basis" => "total",
        "alcohol_g" => 0,
        "confidence" => "high"
      })

    assert partial["alcohol_g"] == 0
    assert partial["kcal"] == nil

    assert Identify.parse_nutrition_label(%{
             "basis" => "per_100g",
             "confidence" => "high",
             "kcal" => nil,
             "protein_g" => nil,
             "carbs_g" => nil,
             "fat_g" => nil
           }) == nil

    assert Identify.parse_nutrition_label(%{"kcal" => "", "confidence" => "high"}) == nil
    assert Identify.parse_nutrition_label(nil) == nil
  end

  test "build_macros_user_prompt weaves in cuisine + role" do
    prompt =
      Identify.build_macros_user_prompt("Espresso", "liquid", %{
        cuisine: "italian",
        dish_role: "drink"
      })

    assert prompt =~ "Food: Espresso"
    assert prompt =~ "Cuisine: italian"
    assert prompt =~ "Role in meal: drink"
  end

  # ── gateway: google provider pin ─────────────────────────────────────────────

  test "OpenRouter pins Google providers only for google/ models" do
    google = Mcp.Llm.Providers.OpenRouter.build_body("google/gemini-3.5-flash", [], [])
    assert google["provider"] == %{"order" => ["Google AI Studio", "Google Vertex"]}

    refute Map.has_key?(
             Mcp.Llm.Providers.OpenRouter.build_body("anthropic/claude-opus-4.8", [], []),
             "provider"
           )
  end
end
