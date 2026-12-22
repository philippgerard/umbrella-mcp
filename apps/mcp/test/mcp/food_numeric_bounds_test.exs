defmodule Mcp.FoodNumericBoundsTest do
  use ExUnit.Case, async: false

  alias Mcp.Food.{Identify, Lookup, NutrientBounds, StatedNutrientProvenance}
  alias Mcp.Repos.{Food, Llm}

  setup do
    food_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Food, shared: true)
    llm_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Llm, shared: true)

    on_exit(fn ->
      Application.delete_env(:mcp, :llm_request)
      Application.delete_env(:mcp, :off_request)
      Ecto.Adapters.SQL.Sandbox.stop_owner(food_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm_owner)
    end)

    :ok
  end

  test "shared bounds accept zero nutrients and ordinary operational boundaries" do
    assert NutrientBounds.valid_portion?(0.001)
    assert NutrientBounds.valid_portion?(100_000)
    refute NutrientBounds.valid_portion?(0)
    refute NutrientBounds.valid_portion?(-1)
    refute NutrientBounds.valid_portion?(100_000.001)
    refute NutrientBounds.valid_portion?(1.0e308)

    assert NutrientBounds.valid_per_100g?("alcohol_per_100g", 0)
    assert NutrientBounds.valid_per_100g?("kcal", 950)
    refute NutrientBounds.valid_per_100g?("kcal", 951)
    assert NutrientBounds.valid_consumed?("sodium_mg", 100_000_000)
    refute NutrientBounds.valid_consumed?("sodium_mg", 100_000_001)

    assert {%{"kcal_per_100g" => 950, "alcohol_per_100g" => nil}, false} =
             NutrientBounds.sanitize_per_100g(%{
               "kcal_per_100g" => 950,
               "alcohol_per_100g" => 1.0e308
             })
             |> then(fn {bounded, valid?} ->
               {Map.take(bounded, ["kcal_per_100g", "alcohol_per_100g"]), valid?}
             end)

    assert {:ok, 950_000.0} =
             NutrientBounds.scale_per_100g("kcal_per_100g", 950, 100_000)

    assert {:ok, 950.0} = NutrientBounds.normalize_consumed("kcal", 950_000, 100_000)
    assert :error = NutrientBounds.scale_per_100g("kcal", 1.0e308, 1.0e308)
  end

  test "identifier schema mirrors central bounds and runtime drops an extreme portion" do
    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, opts ->
      schema = opts[:response_format]["json_schema"]["schema"]
      item_schema = schema["properties"]["items"]["items"]["properties"]

      assert item_schema["portion_g"] == %{
               "type" => ["number", "null"],
               "minimum" => 0.001,
               "maximum" => 100_000
             }

      assert item_schema["nutrition_label"]["properties"]["kcal"]["maximum"] == 950_000

      {:ok,
       %{
         text:
           Jason.encode!(%{
             "items" => [identified_payload(%{"portion_g" => 1.0e308})]
           }),
         usage: %{},
         model: "stub/model"
       }}
    end)

    assert {:ok, [item]} = Identify.identify(%{description: "one item"})
    assert item["portion_g"] == nil
    assert item["portion_confidence"] == "low"
  end

  test "an invalid stated sibling cannot erase an explicit zero overlay" do
    parsed =
      Identify.parse_nutrition_label(%{
        "basis" => "total",
        "confidence" => "high",
        "kcal" => 1.0e308,
        "alcohol_g" => 0
      })

    assert parsed["kcal"] == nil
    assert parsed["alcohol_g"] == 0
    assert "kcal" in parsed["_invalid_fields"]

    base = %{
      "food_label" => "Bounded claim",
      "identity_kind" => "generic",
      "portion_g" => 200,
      "nutrition_source" => "llm",
      "nutrition_confidence" => "low",
      "nutrients_per_100g" => %{
        "kcal_per_100g" => 100,
        "protein_per_100g" => 1,
        "carbs_per_100g" => 10,
        "fat_per_100g" => 1,
        "alcohol_per_100g" => 17
      }
    }

    overlaid =
      Lookup.apply_stated_nutrients(base, %{
        "nutrition_label" => parsed,
        "portion_g" => 200
      })

    assert overlaid["nutrients_per_100g"]["alcohol_per_100g"] == 0.0
    assert overlaid["nutrients_per_100g"]["kcal_per_100g"] == 100
    assert overlaid["nutrition_confidence"] == "low"

    assert overlaid["stated_nutrient_provenance"]["fields"]["alcohol_g"]["value"] == 0
    refute Map.has_key?(overlaid["stated_nutrient_provenance"]["fields"], "kcal")
  end

  test "invalid serving and basis scaling fail closed without unsafe multiplication" do
    parsed =
      Identify.parse_nutrition_label(%{
        "basis" => "per_serving",
        "serving_g" => 1.0e308,
        "confidence" => "high",
        "protein_g" => 10
      })

    assert parsed["serving_g"] == nil
    assert parsed["_invalid_serving"]
    assert Lookup.stated_nutrients_to_per_100g(parsed, 100) == nil
    assert Lookup.label_to_per_100g(Map.put(parsed, "kcal", 100), 100) == nil

    assert Lookup.apply_serving_size(nil, "2 cans", 60_000) == nil

    assert Lookup.apply_serving_size(nil, "1 can", 100_000) == %{
             "portion_g" => 100_000,
             "portion_confidence" => "high"
           }

    assert Lookup.density_adjust_grams("Honey", 100_000, "100000ml") == nil
  end

  test "consumed scaling is bounded and never multiplies extreme operands" do
    assert Lookup.consumed_from_per_100g(%{"kcal_per_100g" => 950}, 100_000)["kcal"] ==
             950_000.0

    assert Lookup.consumed_from_per_100g(%{"kcal_per_100g" => 951}, 100_000)["kcal"] == nil
    assert Lookup.consumed_from_per_100g(%{"kcal_per_100g" => 1.0e308}, 1.0e308)["kcal"] == nil
  end

  test "macro fallback rejects an invalid core and omits an invalid optional field" do
    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, _opts ->
      {:ok,
       %{
         text:
           Jason.encode!(%{
             "kcal_per_100g" => 1.0e308,
             "protein_per_100g" => 1,
             "carbs_per_100g" => 1,
             "fat_per_100g" => 1
           }),
         usage: %{},
         model: "stub/model"
       }}
    end)

    assert {:error, "macros: invalid nutrient vector"} =
             Identify.llm_macros_per_100g("Synthetic food", "homemade")

    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, _opts ->
      {:ok,
       %{
         text:
           Jason.encode!(%{
             "kcal_per_100g" => 100,
             "protein_per_100g" => 5,
             "carbs_per_100g" => 10,
             "fat_per_100g" => 4,
             "caffeine_per_100g" => 1.0e308
           }),
         usage: %{},
         model: "stub/model"
       }}
    end)

    assert {:ok, %{"per100g" => bounded}} =
             Identify.llm_macros_per_100g("Synthetic food", "homemade")

    assert bounded["caffeine_per_100g"] == nil
  end

  test "persisted provenance applies field-aware rather than generic numeric bounds" do
    provenance =
      StatedNutrientProvenance.from_label(
        %{
          "basis" => "per_100g",
          "basis_unit" => "mass",
          "serving_g" => nil,
          "confidence" => "high",
          "caffeine_mg" => 100_001,
          "alcohol_g" => 0
        },
        %{
          "caffeine_per_100g" => 100_001,
          "alcohol_per_100g" => 0
        }
      )

    assert provenance["fields"]["alcohol_g"]["value"] == 0
    refute Map.has_key?(provenance["fields"], "caffeine_mg")
    assert is_binary(StatedNutrientProvenance.encode(provenance))
  end

  test "authoritative barcode lookup bounds an invalid provider nutrient vector" do
    Application.put_env(:mcp, :off_request, fn _url, _headers ->
      {:ok, 200,
       Jason.encode!(%{
         "status" => 1,
         "product" => %{
           "code" => "9900000000001",
           "product_name" => "Malformed drink",
           "nutriments" => %{
             "energy-kcal_100g" => 1.0e308,
             "proteins_100g" => 0,
             "carbohydrates_100g" => 0,
             "fat_100g" => 0,
             "alcohol_100g" => 0
           }
         }
       })}
    end)

    identified =
      identified_payload(%{
        "label" => "Malformed drink",
        "identity_kind" => "liquid",
        "barcode_hint" => "9900000000001"
      })

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["identity_source"] == "barcode"
    assert item["nutrition_confidence"] == "low"
    assert item["nutrients_per_100g"]["kcal_per_100g"] == nil
    assert item["nutrients_per_100g"]["alcohol_per_100g"] == 0
  end

  test "legacy exact memory cannot reintroduce an invalid vector or portion" do
    Food.query!(
      """
      INSERT INTO food_memory (
        normalized_label, food_label, nutrition_source, nutrition_source_ref,
        kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g,
        typical_portion_g, hit_count, last_confirmed_at, created_at
      ) VALUES (?,?,?,?,?,?,?,?,?,1,0,0)
      """,
      [
        "legacy bounds",
        "Legacy bounds",
        "manual",
        "legacy",
        1.0e308,
        0,
        0,
        0,
        1.0e308
      ]
    )

    identified =
      identified_payload(%{
        "label" => "Legacy bounds",
        "portion_g" => nil,
        "portion_desc" => nil,
        "portion_confidence" => "low"
      })

    assert {:ok, item} = Lookup.resolve_item(identified)
    assert item["nutrition_source"] == "manual"
    assert item["nutrition_confidence"] == "low"
    assert item["portion_g"] == nil
    assert item["portion_confidence"] == "low"
    assert item["nutrients_per_100g"]["kcal_per_100g"] == nil
  end

  defp identified_payload(overrides) do
    Map.merge(
      %{
        "label" => "Test food",
        "identity_kind" => "generic",
        "identity_confidence" => "high",
        "portion_g" => 100,
        "portion_desc" => "100g",
        "portion_confidence" => "high",
        "suggested_search_terms" => ["test food"],
        "barcode_hint" => nil,
        "nutrition_label" => nil,
        "dish_role" => "main",
        "cuisine" => "other"
      },
      overrides
    )
  end
end
