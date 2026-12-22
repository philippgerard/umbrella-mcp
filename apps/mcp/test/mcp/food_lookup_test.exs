defmodule Mcp.FoodLookupTest do
  use ExUnit.Case, async: false

  alias Mcp.Food.{Cache, Off, Usda, Pipeline}
  alias Mcp.Repos.Food, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  # ── cache ─────────────────────────────────────────────────────────────────────

  test "cache put/get round-trips a JSON payload" do
    key = Cache.cache_key("off", "product", "  5012345 ")
    assert key == "off:product:5012345"

    Cache.put(
      key,
      %{"chosen" => %{"food_label" => "Cola"}, "match_score" => 1},
      Cache.ttl_barcode()
    )

    assert %{"chosen" => %{"food_label" => "Cola"}, "match_score" => 1} = Cache.get(key)
  end

  test "cache get evicts an expired row and returns nil" do
    key = Cache.cache_key("usda", "search", "rice")
    Cache.put(key, %{"x" => 1}, Cache.ttl_search())
    # Force expiry in the past.
    Repo.query!("UPDATE food_lookup_cache SET expires_at = 0 WHERE cache_key = ?", [key])
    assert Cache.get(key) == nil

    assert %{rows: [[0]]} =
             Repo.query!("SELECT COUNT(*) FROM food_lookup_cache WHERE cache_key = ?", [key])
  end

  test "cache get returns nil for a missing key" do
    assert Cache.get("off:product:does-not-exist") == nil
  end

  # ── OFF parsing ──────────────────────────────────────────────────────────────

  test "nutriments_from_off normalizes sodium and caffeine g→mg" do
    n =
      Off.nutriments_from_off(%{
        "energy-kcal_100g" => 42,
        "proteins_100g" => 0.5,
        "carbohydrates_100g" => 11,
        "fat_100g" => 0,
        "sodium_100g" => 0.5,
        "caffeine_100g" => 0.032,
        "sugars_100g" => 10.6
      })

    assert n["kcal_per_100g"] == 42
    assert n["sodium_per_100g"] == 500.0
    assert n["caffeine_per_100g"] == 32.0
    assert n["sugar_per_100g"] == 10.6
    # absent fields are nil, not 0
    assert n["fiber_per_100g"] == nil
  end

  test "product_to_match builds a Branded match and gates on kcal" do
    m =
      Off.product_to_match(%{
        "code" => "5012345",
        "product_name" => "Cola",
        "brands" => "Acme",
        "serving_quantity" => "30",
        "nutriments" => %{
          "energy-kcal_100g" => 42,
          "proteins_100g" => 0,
          "carbohydrates_100g" => 11,
          "fat_100g" => 0
        }
      })

    assert m["source"] == "off"
    assert m["source_ref"] == "off:5012345"
    assert m["data_type"] == "Branded"
    assert m["food_label"] == "Cola"
    assert m["brand"] == "Acme"
    assert m["serving_g"] == 30.0
    assert m["completeness"] == 1.0

    # no kcal → no match
    assert Off.product_to_match(%{"code" => "1", "nutriments" => %{"proteins_100g" => 5}}) == nil
  end

  # ── USDA parsing ──────────────────────────────────────────────────────────────

  test "get_nutrient reads both search (nutrientId/value) and detail (nutrient.id/amount) shapes" do
    search_food = %{"foodNutrients" => [%{"nutrientId" => 1008, "value" => 130}]}
    detail_food = %{"foodNutrients" => [%{"nutrient" => %{"id" => 1008}, "amount" => 130}]}
    assert Usda.get_nutrient(search_food, [1008, 2047, 2048]) == 130
    assert Usda.get_nutrient(detail_food, [1008, 2047, 2048]) == 130
    assert Usda.get_nutrient(%{"foodNutrients" => []}, [1003]) == nil
  end

  test "food_to_match gates on kcal and reads a g/ml serving size" do
    food = %{
      "fdcId" => 999,
      "description" => "Rice, white, cooked",
      "dataType" => "SR Legacy",
      "servingSize" => 158,
      "servingSizeUnit" => "g",
      "foodNutrients" => [
        %{"nutrientId" => 1008, "value" => 130},
        %{"nutrientId" => 1003, "value" => 2.7},
        %{"nutrientId" => 1005, "value" => 28},
        %{"nutrientId" => 1004, "value" => 0.3}
      ]
    }

    m = Usda.food_to_match(food)
    assert m["source_ref"] == "usda:999"
    assert m["data_type"] == "SR Legacy"
    assert m["serving_g"] == 158
    assert m["completeness"] == 1.0

    # serving unit that isn't a mass → nil; no kcal → no match
    assert Usda.food_to_match(%{food | "servingSizeUnit" => "cup"})["serving_g"] == nil
    assert Usda.food_to_match(%{"fdcId" => 1, "foodNutrients" => []}) == nil
  end

  test "similarity_score rewards a head-noun match and penalizes processed modifiers" do
    assert Usda.similarity_score("Spaghetti, cooked", "spaghetti") > 0.5
    # processed modifier in the query (label) not in the search term → penalized
    plain = Usda.similarity_score("Tomato", "tomato")
    processed = Usda.similarity_score("Tomato powder", "tomato")
    assert processed < plain
    assert Usda.similarity_score("anything", "") == 0.0
  end

  test "rank prefers Foundation/SR Legacy and tags alternatives with _alt_score" do
    foods = [
      %{
        "fdcId" => 1,
        "description" => "Clam chowder soup",
        "dataType" => "Branded",
        "foodNutrients" => [
          %{"nutrientId" => 1008, "value" => 80},
          %{"nutrientId" => 1003, "value" => 3},
          %{"nutrientId" => 1005, "value" => 8},
          %{"nutrientId" => 1004, "value" => 3}
        ]
      },
      %{
        "fdcId" => 2,
        "description" => "Clams, cooked",
        "dataType" => "SR Legacy",
        "foodNutrients" => [
          %{"nutrientId" => 1008, "value" => 148},
          %{"nutrientId" => 1003, "value" => 25},
          %{"nutrientId" => 1005, "value" => 5},
          %{"nutrientId" => 1004, "value" => 2}
        ]
      }
    ]

    r = Usda.rank(foods, "clams")
    assert r["chosen"]["source_ref"] == "usda:2"
    assert [alt] = r["alternatives"]
    assert alt["source_ref"] == "usda:1"
    assert is_number(alt["_alt_score"])
    assert Usda.rank([], "clams")["chosen"] == nil
  end

  # ── pipeline item shaping ────────────────────────────────────────────────────

  test "off_item produces a high-confidence barcode item; nil portion → low portion confidence" do
    off = %{
      "chosen" => %{
        "source_ref" => "off:5012345",
        "data_type" => "Branded",
        "food_label" => "Cola",
        "nutriments" => %{"kcal_per_100g" => 42}
      },
      "match_score" => 1,
      "alternatives" => []
    }

    item = Pipeline.off_item(off, nil, nil)
    assert item["identity_source"] == "barcode"
    assert item["identity_kind"] == "branded"
    assert item["nutrition_source"] == "off"
    assert item["nutrition_confidence"] == "high"
    assert item["portion_confidence"] == "low"
    assert item["nutrients_per_100g"] == %{"kcal_per_100g" => 42}
  end

  test "barcode item shaping bounds provider nutrients and explicit portions" do
    off = %{
      "chosen" => %{
        "source_ref" => "off:5012345",
        "data_type" => "Branded",
        "food_label" => "Malformed cola",
        "nutriments" => %{
          "kcal_per_100g" => 1.0e308,
          "protein_per_100g" => 0,
          "alcohol_per_100g" => 0
        }
      },
      "match_score" => 1,
      "alternatives" => []
    }

    item = Pipeline.off_item(off, -10, "invalid")

    assert item["portion_g"] == nil
    assert item["portion_confidence"] == "low"
    assert item["nutrition_confidence"] == "low"

    assert item["nutrients_per_100g"] == %{
             "kcal_per_100g" => nil,
             "protein_per_100g" => 0,
             "alcohol_per_100g" => 0
           }
  end

  test "usda_item passes the match score through and infers portion source" do
    usda = %{
      "chosen" => %{
        "source_ref" => "usda:7",
        "data_type" => "Branded",
        "food_label" => "Bar",
        "nutriments" => %{"kcal_per_100g" => 400}
      },
      "match_score" => 0.82,
      "alternatives" => []
    }

    no_grams = Pipeline.usda_item(usda, nil, nil)
    assert no_grams["nutrition_source"] == "usda"
    assert no_grams["nutrition_match_score"] == 0.82
    assert no_grams["portion_source"] == "llm"

    with_grams = Pipeline.usda_item(usda, 50, "1 bar")
    assert with_grams["portion_source"] == "user"
    assert with_grams["portion_confidence"] == "high"
  end
end
