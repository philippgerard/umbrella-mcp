defmodule Mcp.FoodReanalysisTest do
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Edit, Entry, Lookup, Memory}
  alias Mcp.Repos.Food, as: Repo

  @repo_query_event [:mcp, :repo, :query]

  setup do
    food = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    llm = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Llm, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(food)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm)
      Application.delete_env(:mcp, :llm_request)
      Application.delete_env(:mcp, :off_request)
    end)

    :ok
  end

  test "non-forced reanalysis reconciles a manual item with its regenerated identity" do
    remember_rice!()
    entry = entry!("two portions of cooked rice")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{"food_label" => "Old estimate", "portion_g" => 100}),
      resolved_item(%{
        "food_label" => "Rice, cooked",
        "portion_g" => 200,
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "usda:manual-correction",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 175,
          "protein_per_100g" => 4,
          "carbs_per_100g" => 35,
          "fat_per_100g" => 1
        }
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 1", [entry.id])
    mark_legacy_confirmation!(manual_id)

    stub_identification([
      identified_item(%{"portion_g" => 100, "portion_desc" => "first portion"}),
      identified_item(%{"portion_g" => 200, "portion_desc" => "second portion"})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert length(result["items"]) == 2

    assert %{rows: rows} =
             Repo.query!(
               "SELECT id, position, food_label, portion_g, nutrition_source, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )

    assert [
             [_regenerated_id, 0, "Cooked rice", 100.0, "manual", 130.0],
             [^manual_id, 1, "Cooked rice", 200.0, "manual", 350.0]
           ] = rows
  end

  test "stable barcode provenance reconciles a renamed regenerated item in place" do
    entry = entry!("5012345", "barcode")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Owner-corrected package",
        "identity_source" => "barcode",
        "identity_kind" => "branded",
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "off:5012345"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    mark_legacy_confirmation!(manual_id)

    assert {:ok, _} =
             Edit.update_item(%{"id" => manual_id, "food_label" => "Owner-corrected package"})

    Application.put_env(:mcp, :off_request, fn _url, _headers ->
      {:ok, 200,
       Jason.encode!(%{
         "status" => 1,
         "product" => %{
           "code" => "5012345",
           "product_name" => "Renamed package",
           "brands" => "Example",
           "nutriments" => %{
             "energy-kcal_100g" => 68,
             "proteins_100g" => 2.4,
             "carbohydrates_100g" => 12,
             "fat_100g" => 1.4
           }
         }
       })}
    end)

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)

    assert [%{"food_label" => "Owner-corrected package", "nutrition_source" => "manual"}] =
             result["items"]

    assert [[^manual_id, "Owner-corrected package"]] =
             rows("SELECT id, food_label FROM food_items WHERE entry_id = ?", [entry.id])
  end

  test "a partial barcode nutrient edit refreshes untouched provider values and later rescales them" do
    barcode = "5099999000012"
    entry = entry!(barcode, "barcode")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Original package",
        "identity_source" => "barcode",
        "identity_kind" => "branded",
        "portion_source" => "user",
        "portion_g" => 200,
        "nutrition_source" => "off",
        "nutrition_source_ref" => "off:#{barcode}",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 68,
          "protein_per_100g" => 2.4,
          "carbs_per_100g" => 12,
          "fat_per_100g" => 1.4,
          "alcohol_per_100g" => 5
        }
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "alcohol_g" => 0})

    Application.put_env(:mcp, :off_request, fn _url, _headers ->
      {:ok, 200,
       Jason.encode!(%{
         "status" => 1,
         "product" => %{
           "code" => barcode,
           "product_name" => "Refreshed package",
           "brands" => "Example",
           "nutriments" => %{
             "energy-kcal_100g" => 100,
             "proteins_100g" => 4,
             "carbohydrates_100g" => 15,
             "fat_100g" => 2,
             "alcohol_100g" => 9
           }
         }
       })}
    end)

    assert {:ok, refreshed} = Edit.reanalyze_entry(entry.id)

    assert [item] = refreshed["items"]
    assert one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id]) == item_id
    assert item["nutrition_source"] == "manual"
    assert item["kcal"] == 200.0
    assert item["alcohol_g"] == 0.0

    assert [["high", 100.0, stored_alcohol]] =
             rows(
               "SELECT nutrition_confidence, kcal_per_100g, alcohol_per_100g FROM food_items WHERE id = ?",
               [item_id]
             )

    assert stored_alcohol == 0

    assert Memory.get("Refreshed package") == nil

    assert {:ok, %{"item" => resized}} =
             Edit.update_item(%{"id" => item_id, "portion_g" => 100})

    assert resized["kcal"] == 100.0
    assert resized["protein_g"] == 4.0
    assert resized["carbs_g"] == 15.0
    assert resized["fat_g"] == 2.0
    assert resized["alcohol_g"] == 0.0
  end

  test "a partial label nutrient edit refreshes the other stated fields" do
    entry = entry!("owner-labelled drink")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Owner-labelled drink",
        "identity_kind" => "liquid",
        "nutrition_source" => "label",
        "nutrition_source_ref" => "label:per_100g",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 50,
          "protein_per_100g" => 1,
          "carbs_per_100g" => 10,
          "fat_per_100g" => 1,
          "alcohol_per_100g" => 4
        }
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "alcohol_g" => 0})

    stub_identification([
      identified_item(%{
        "label" => "Owner-labelled drink",
        "identity_kind" => "liquid",
        "nutrition_label" => %{
          "basis" => "per_100g",
          "basis_unit" => "mass",
          "serving_g" => nil,
          "kcal" => 100,
          "protein_g" => 5,
          "carbs_g" => 15,
          "fat_g" => 2,
          "sugar_g" => nil,
          "fiber_g" => nil,
          "sodium_mg" => nil,
          "water_ml" => nil,
          "caffeine_mg" => nil,
          "alcohol_g" => nil,
          "confidence" => "high"
        }
      })
    ])

    assert {:ok, refreshed} = Edit.reanalyze_entry(entry.id)
    assert [item] = refreshed["items"]
    assert one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id]) == item_id
    assert item["nutrition_source"] == "manual"
    assert item["kcal"] == 200.0
    assert item["alcohol_g"] == 0.0

    assert [["high", 100.0, stored_alcohol]] =
             rows(
               "SELECT nutrition_confidence, kcal_per_100g, alcohol_per_100g FROM food_items WHERE id = ?",
               [item_id]
             )

    assert stored_alcohol == 0
  end

  test "matching memory provenance reconciles an item after its position shifts" do
    remember!("New side", "memory:new side", 45)
    remember!("Stable product", "memory:stable product", 120)
    entry = entry!("new side and stable product")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Stable product",
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "memory:stable product"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    stub_identification([
      identified_item(%{"label" => "New side", "portion_g" => 80}),
      identified_item(%{"label" => "Stable product", "portion_g" => 100})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)

    assert Enum.map(result["items"], & &1["food_label"]) == [
             "New side",
             "Stable product"
           ]

    assert [[_generated_id, 0, "New side"], [^manual_id, 1, "Stable product"]] =
             rows(
               "SELECT id, position, food_label FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )
  end

  test "a memory source ref cannot anchor a different stored food label" do
    remember!("Unrelated beta", "memory:unrelated beta", 45)
    remember!("Wrong key", "memory:wrong key", 120)
    entry = entry!("unrelated beta and wrong key")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Owner alpha",
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "memory:wrong key",
        "nutrition_confidence" => "high"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    stub_identification([
      identified_item(%{"label" => "Unrelated beta", "portion_g" => 80}),
      identified_item(%{"label" => "Wrong key", "portion_g" => 100})
    ])

    before =
      rows("SELECT id, position, food_label FROM food_items WHERE entry_id = ?", [entry.id])

    assert {:error, message} = Edit.reanalyze_entry(entry.id)
    assert message =~ "could not safely reconcile manual items"
    assert [[^manual_id, 0, "Owner alpha"]] = before

    assert rows("SELECT id, position, food_label FROM food_items WHERE entry_id = ?", [entry.id]) ==
             before
  end

  test "reanalysis derives review status from the reconciled rows" do
    remember_rice!()
    entry = entry!("cooked rice")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Cooked rice",
        "nutrition_source" => "manual",
        "nutrition_confidence" => "high"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "portion_g" => 200})

    stub_identification([
      identified_item(%{
        "portion_confidence" => "low"
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert result["status"] == "analyzed"
    assert [%{"nutrition_source" => "manual"}] = result["items"]
  end

  test "a label-only owner correction remains authoritative without duplicating its slot" do
    remember_rice!()
    entry = entry!("cooked rice")
    Food.persist_pipeline_items(entry.id, [resolved_item(%{})])
    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    assert {:ok, %{"item" => edited}} =
             Edit.update_item(%{"id" => item_id, "food_label" => "Owner's rice"})

    assert edited["nutrition_source"] == "usda"
    assert Jason.decode!(edited["manual_overrides"]) == ["food_label"]

    stub_identification([identified_item(%{})])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert [%{"food_label" => "Owner's rice"}] = result["items"]

    assert [[^item_id, 0, "Owner's rice"]] =
             rows(
               "SELECT id, position, food_label FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )
  end

  test "a notes-only correction survives while stale unconfirmed nutrition is refreshed" do
    entry = entry!("cooked rice")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:stale",
        "nutrition_confidence" => "low"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "notes" => "owner note"})

    remember_rice!()
    stub_identification([identified_item(%{})])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)

    assert [
             %{
               "food_label" => "Cooked rice",
               "notes" => "owner note",
               "nutrition_source" => "manual",
               "kcal" => 260.0
             }
           ] = result["items"]

    assert [[^item_id, "owner note", "memory:cooked rice", 130.0, 260.0]] =
             rows(
               "SELECT id, notes, nutrition_source_ref, kcal_per_100g, kcal FROM food_items WHERE entry_id = ?",
               [entry.id]
             )
  end

  test "label and portion corrections keep their dimensions while adopting fresh nutrition" do
    entry = entry!("cooked rice")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:stale",
        "nutrition_confidence" => "low"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    assert {:ok, _} =
             Edit.update_item(%{
               "id" => item_id,
               "food_label" => "Owner rice",
               "portion_g" => 250,
               "portion_desc" => "large bowl"
             })

    remember_rice!()
    stub_identification([identified_item(%{})])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)

    assert [
             %{
               "food_label" => "Owner rice",
               "identity_source" => "manual",
               "portion_g" => 250.0,
               "portion_desc" => "large bowl",
               "nutrition_source" => "manual",
               "kcal" => 325.0
             }
           ] = result["items"]

    assert [[^item_id, "manual", "manual", "memory:cooked rice", 130.0, 325.0]] =
             rows(
               "SELECT id, identity_source, portion_source, nutrition_source_ref, kcal_per_100g, kcal FROM food_items WHERE entry_id = ?",
               [entry.id]
             )
  end

  test "accent-equivalent labels reconcile one preserved item without a duplicate" do
    remember!("Creme brulee", "memory:creme brulee", 220)
    entry = entry!("Creme brulee")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Crème brûlée",
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "manual:owner",
        "nutrition_confidence" => "high",
        "dish_role" => "dessert"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    assert {:ok, _} = Edit.update_item(%{"id" => manual_id, "food_label" => "Crème brûlée"})

    stub_identification([
      identified_item(%{"label" => "Creme brulee", "dish_role" => "dessert"})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert [%{"food_label" => "Crème brûlée", "nutrition_source" => "manual"}] = result["items"]

    assert [[^manual_id, 0, "Crème brûlée"]] =
             rows(
               "SELECT id, position, food_label FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )
  end

  test "a non-Latin manual item reconciles its same-position counterpart once" do
    entry = entry!("味噌汁と麻婆豆腐")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{"food_label" => "味噌汁", "portion_g" => 150}),
      resolved_item(%{
        "food_label" => "麻婆豆腐",
        "portion_g" => 250,
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "manual:owner",
        "nutrition_confidence" => "high"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 1", [entry.id])

    stub_identification_with_macro_fallback([
      identified_item(%{"label" => "味噌汁", "portion_g" => 150}),
      identified_item(%{"label" => "麻婆豆腐", "portion_g" => 250})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert Enum.map(result["items"], & &1["food_label"]) == ["味噌汁", "麻婆豆腐"]

    assert [[_generated_id, 0, "味噌汁"], [^manual_id, 1, "麻婆豆腐"]] =
             rows(
               "SELECT id, position, food_label FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )

    assert one("SELECT COUNT(*) FROM food_items WHERE entry_id = ? AND food_label = ?", [
             entry.id,
             "麻婆豆腐"
           ]) == 1
  end

  test "a legacy low-confidence whole-item confirmation survives without food memory" do
    entry = entry!("麻婆豆腐")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "麻婆豆腐",
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "off:legacy-confirmation",
        "nutrition_confidence" => "low",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 150,
          "protein_per_100g" => 8,
          "carbs_per_100g" => 10,
          "fat_per_100g" => 9
        }
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert Memory.get("麻婆豆腐") == nil

    mark_legacy_confirmation!(item_id)

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "麻婆豆腐",
        "identity_kind" => "homemade",
        "portion_g" => 200
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert result["status"] == "analyzed"
    assert [item] = result["items"]
    assert one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id]) == item_id
    assert item["nutrition_source"] == "manual"
    assert item["kcal"] == 300.0

    assert [["high", 150.0]] =
             rows("SELECT nutrition_confidence, kcal_per_100g FROM food_items WHERE id = ?", [
               item_id
             ])
  end

  test "an ambiguous manual legacy row without confirmation evidence is not promoted" do
    entry = entry!("Manual legacy")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Manual legacy",
        "nutrition_source" => "manual",
        "nutrition_source_ref" => "import:legacy",
        "nutrition_confidence" => "low",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 999,
          "protein_per_100g" => 8,
          "carbs_per_100g" => 10,
          "fat_per_100g" => 9
        }
      })
    ])

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "Manual legacy",
        "identity_kind" => "homemade",
        "portion_g" => 200
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert result["status"] == "needs_review"
    assert [item] = result["items"]
    assert item["nutrition_source"] == "llm"
    refute item["nutrition_confidence"] == "high"
    refute item["kcal_per_100g"] == 999
  end

  test "confirmation preserves a per-100g-only vector until a later portion is known" do
    entry = entry!("豆腐料理")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "豆腐料理",
        "portion_g" => nil,
        "portion_desc" => nil,
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 80,
          "protein_per_100g" => 9,
          "carbs_per_100g" => 3,
          "fat_per_100g" => 4
        }
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, %{"item" => confirmed}} = Edit.confirm_item(item_id)
    assert confirmed["kcal"] == nil
    assert confirmed["kcal_per_100g"] == 80.0

    assert %{
             "normalized_label" => "豆腐料理",
             "kcal_per_100g" => 80.0,
             "typical_portion_g" => nil
           } = Memory.get("豆腐料理")

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "豆腐料理",
        "identity_kind" => "homemade",
        "portion_g" => 250,
        "portion_desc" => "one serving"
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert result["status"] == "analyzed"
    assert [item] = result["items"]
    assert one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id]) == item_id
    assert item["nutrition_source"] == "manual"
    assert item["kcal"] == 200.0
    assert item["protein_g"] == 22.5

    assert [[80.0, 9.0]] =
             rows("SELECT kcal_per_100g, protein_per_100g FROM food_items WHERE id = ?", [
               item_id
             ])
  end

  test "confirmation canonicalizes a consumed-only vector against its prior portion" do
    entry = entry!("Canonical bowl")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Canonical bowl",
        "portion_g" => 100,
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    Repo.query!(
      "UPDATE food_items SET kcal_per_100g = NULL, protein_per_100g = NULL, carbs_per_100g = NULL, fat_per_100g = NULL, kcal = 200, protein_g = 10, carbs_g = 20, fat_g = 5 WHERE id = ?",
      [item_id]
    )

    assert {:ok, %{"item" => confirmed}} = Edit.confirm_item(item_id)
    assert confirmed["kcal_per_100g"] == 200.0
    assert confirmed["protein_per_100g"] == 10.0

    stub_identification([
      identified_item(%{
        "label" => "Canonical bowl",
        "portion_g" => 200,
        "portion_desc" => "large bowl"
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert [%{"kcal" => 400.0, "protein_g" => 20.0}] = result["items"]
    assert one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id]) == item_id

    assert [[200.0, 10.0, 400.0, 20.0]] =
             rows(
               "SELECT kcal_per_100g, protein_per_100g, kcal, protein_g FROM food_items WHERE id = ?",
               [item_id]
             )
  end

  test "whole confirmation round-trips normalized water through exact food memory" do
    entry = entry!("Owner hydration drink")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Owner hydration drink",
        "identity_kind" => "liquid",
        "portion_g" => nil,
        "portion_desc" => nil,
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 48,
          "protein_per_100g" => 1,
          "carbs_per_100g" => 10,
          "fat_per_100g" => 0,
          "water_per_100g" => 88
        }
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.confirm_item(item_id)
    assert Memory.get("Owner hydration drink")["water_per_100g"] == 88.0

    assert {:ok, resolved} =
             Lookup.resolve_item(
               identified_item(%{
                 "label" => "Owner hydration drink",
                 "identity_kind" => "liquid",
                 "portion_g" => 250,
                 "portion_desc" => "one bottle",
                 "dish_role" => "drink"
               })
             )

    assert resolved["nutrition_source"] == "manual"
    assert resolved["nutrients_per_100g"]["water_per_100g"] == 88.0

    assert Lookup.consumed_from_per_100g(resolved["nutrients_per_100g"], 250)["water_ml"] ==
             220.0
  end

  test "position and normalized identity reconcile a nutrient-only manual correction after paraphrase" do
    entry = entry!("berry smoothie")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Berry smoothie",
        "identity_kind" => "liquid",
        "dish_role" => "drink",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "kcal" => 333})

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "Smoothie with berries",
        "identity_kind" => "homemade",
        "dish_role" => "drink"
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert [preserved] = result["items"]
    assert preserved["food_label"] == "Smoothie with berries"
    assert preserved["kcal"] == 333.0
    assert result["status"] == "needs_review"

    assert [[^item_id, 0, "low"]] =
             rows(
               "SELECT id, position, nutrition_confidence FROM food_items WHERE entry_id = ?",
               [entry.id]
             )
  end

  test "same-slot synonym drift reconciles a manual correction exactly once" do
    entry = entry!("garbanzo beans")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Garbanzo beans",
        "identity_kind" => "generic",
        "dish_role" => "main",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "kcal" => 333})

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "Chickpeas",
        "suggested_search_terms" => [],
        "identity_kind" => "generic",
        "dish_role" => "main"
      })
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert [%{"food_label" => "Chickpeas", "kcal" => 333.0}] = result["items"]
    assert result["status"] == "needs_review"

    assert [[^item_id, 0, "Chickpeas", 333.0]] =
             rows(
               "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ?",
               [entry.id]
             )
  end

  test "an exact all-row anchor bounds a residual synonym match" do
    entry = entry!("rice and garbanzo beans")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Rice",
        "identity_kind" => "homemade",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      }),
      resolved_item(%{
        "food_label" => "Garbanzo beans",
        "identity_kind" => "homemade",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })
    ])

    anchor_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 0", [entry.id])
    manual_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 1", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => manual_id, "kcal" => 333})

    stub_identification_with_macro_fallback([
      identified_item(%{"label" => "Rice", "identity_kind" => "homemade"}),
      identified_item(%{"label" => "Chickpeas", "identity_kind" => "homemade"})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert Enum.map(result["items"], & &1["food_label"]) == ["Rice", "Chickpeas"]

    assert [[new_anchor_id, 0, "Rice", 200.0], [^manual_id, 1, "Chickpeas", 333.0]] =
             rows(
               "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )

    refute new_anchor_id == anchor_id
  end

  test "a crossing anchor prevents a manual row from attaching to an unrelated replacement" do
    entry = entry!("replacement and anchor")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Manual food A",
        "identity_kind" => "generic",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      }),
      resolved_item(%{
        "food_label" => "Stable anchor",
        "identity_kind" => "homemade",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 0", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => manual_id, "kcal" => 777})

    stub_identification_with_macro_fallback([
      identified_item(%{"label" => "Stable anchor", "identity_kind" => "homemade"}),
      identified_item(%{"label" => "Unrelated food B", "identity_kind" => "generic"})
    ])

    before =
      rows(
        "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
        [entry.id]
      )

    assert {:error, message} = Edit.reanalyze_entry(entry.id)
    assert message =~ "could not safely reconcile manual items"

    assert [[^manual_id, 0, "Manual food A", 777.0], [_anchor, 1, "Stable anchor", 136.0]] =
             before

    assert rows(
             "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
             [entry.id]
           ) == before
  end

  test "a rejected provider reference is not an identity anchor" do
    barcode = "5099999000099"
    entry = entry!("corrected food, barcode product, and anchor")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Corrected yogurt",
        "identity_kind" => "generic",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:off:#{barcode}",
        "nutrition_confidence" => "low"
      }),
      resolved_item(%{
        "food_label" => "Stable anchor",
        "identity_kind" => "homemade",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 0", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => manual_id, "kcal" => 777})
    stub_off_product(barcode, "Barcode extract")

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "Barcode extract",
        "identity_kind" => "branded",
        "barcode_hint" => barcode
      }),
      identified_item(%{"label" => "Stable anchor", "identity_kind" => "homemade"})
    ])

    before =
      rows(
        "SELECT id, food_label, kcal, nutrition_source FROM food_items WHERE entry_id = ? ORDER BY position",
        [entry.id]
      )

    assert {:error, message} = Edit.reanalyze_entry(entry.id)
    assert message =~ "could not safely reconcile manual items"

    assert [
             [^manual_id, "Corrected yogurt", 777.0, "manual"],
             [_anchor_id, "Stable anchor", 136.0, "llm"]
           ] = before

    assert rows(
             "SELECT id, food_label, kcal, nutrition_source FROM food_items WHERE entry_id = ? ORDER BY position",
             [entry.id]
           ) == before
  end

  test "barcode identity provenance follows a reordered item" do
    barcode = "5099999000105"
    entry = entry!("anchor and barcode product")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "food_label" => "Stable anchor",
        "identity_kind" => "homemade",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      }),
      resolved_item(%{
        "food_label" => "Old barcode name",
        "identity_source" => "barcode",
        "identity_kind" => "branded",
        "nutrition_source" => "off",
        "nutrition_source_ref" => "off:#{barcode}"
      })
    ])

    barcode_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 1", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => barcode_id, "kcal" => 777})
    stub_off_product(barcode, "New barcode name")

    stub_identification_with_macro_fallback([
      identified_item(%{
        "label" => "New barcode name",
        "identity_kind" => "branded",
        "barcode_hint" => barcode
      }),
      identified_item(%{"label" => "Stable anchor", "identity_kind" => "homemade"})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)

    assert [%{"food_label" => "New barcode name", "kcal" => 777.0}, _] =
             result["items"]

    assert [[^barcode_id, 0, "New barcode name", 777.0], [_anchor_id, 1, "Stable anchor", 200.0]] =
             rows(
               "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
               [entry.id]
             )
  end

  test "an ambiguous structural segment fails without duplicating or transferring corrections" do
    entry = entry!("two changed foods")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{"food_label" => "Legacy first", "nutrition_confidence" => "low"}),
      resolved_item(%{"food_label" => "Legacy second", "nutrition_confidence" => "low"})
    ])

    first_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 0", [entry.id])
    second_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 1", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => first_id, "kcal" => 701})
    assert {:ok, _} = Edit.update_item(%{"id" => second_id, "kcal" => 702})

    stub_identification_with_macro_fallback([
      identified_item(%{"label" => "Fresh alpha", "suggested_search_terms" => []}),
      identified_item(%{"label" => "Fresh beta", "suggested_search_terms" => []})
    ])

    before =
      rows("SELECT id, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY id", [
        entry.id
      ])

    assert {:error, message} = Edit.reanalyze_entry(entry.id)
    assert message =~ "could not safely reconcile manual items"

    assert rows("SELECT id, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY id", [
             entry.id
           ]) == before

    assert one("SELECT COUNT(*) FROM food_items WHERE entry_id = ?", [entry.id]) == 2
  end

  test "semantic evidence for one pair cannot license an unrelated same-index transfer" do
    entry = entry!("changed food and apple")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{"food_label" => "Food A", "nutrition_confidence" => "low"}),
      resolved_item(%{"food_label" => "Apple slices", "nutrition_confidence" => "low"})
    ])

    manual_id = one("SELECT id FROM food_items WHERE entry_id = ? AND position = 0", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => manual_id, "kcal" => 777})

    stub_identification_with_macro_fallback([
      identified_item(%{"label" => "Unrelated Food B", "suggested_search_terms" => []}),
      identified_item(%{"label" => "Apple", "suggested_search_terms" => []})
    ])

    before =
      rows(
        "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
        [entry.id]
      )

    assert {:error, message} = Edit.reanalyze_entry(entry.id)
    assert message =~ "could not safely reconcile manual items"
    assert [[^manual_id, 0, "Food A", 777.0], [_apple_id, 1, "Apple slices", 136.0]] = before

    assert rows(
             "SELECT id, position, food_label, kcal FROM food_items WHERE entry_id = ? ORDER BY position",
             [entry.id]
           ) == before
  end

  test "forced reanalysis bypasses reconciliation" do
    entry = entry!("replacement")
    Food.persist_pipeline_items(entry.id, [resolved_item(%{"food_label" => "Manual legacy"})])
    old_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => old_id, "kcal" => 777})

    stub_identification_with_macro_fallback([
      identified_item(%{"label" => "Fresh replacement", "identity_kind" => "homemade"})
    ])

    assert {:ok, result} = Edit.reanalyze_entry(entry.id, true)
    assert [%{"food_label" => "Fresh replacement", "kcal" => 200.0}] = result["items"]
    refute one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id]) == old_id
  end

  test "partial nutrient edits stay review-required across reanalysis until whole-item confirmation" do
    entry = entry!("cooked rice")

    Food.persist_pipeline_items(entry.id, [
      resolved_item(%{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:123",
        "nutrition_confidence" => "low"
      })
    ])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])
    assert {:ok, _} = Edit.update_item(%{"id" => item_id, "alcohol_g" => 0})

    stub_identification_with_macro_fallback([
      identified_item(%{"identity_kind" => "homemade"})
    ])

    assert {:ok, first} = Edit.reanalyze_entry(entry.id)
    assert first["status"] == "needs_review"
    assert [%{"food_label" => "Cooked rice"}] = first["items"]

    assert [[^item_id, "low"]] =
             rows("SELECT id, nutrition_confidence FROM food_items WHERE entry_id = ?", [entry.id])

    assert {:ok, %{"item" => confirmed}} = Edit.confirm_item(item_id)
    assert confirmed["nutrition_confidence"] == "high"

    assert {:ok, second} = Edit.reanalyze_entry(entry.id)
    assert second["status"] == "analyzed"
    assert [%{"food_label" => "Cooked rice"}] = second["items"]

    assert [[^item_id, "high"]] =
             rows("SELECT id, nutrition_confidence FROM food_items WHERE entry_id = ?", [entry.id])
  end

  test "persisted total stated authority survives omission and refreshes untouched nutrition" do
    entry = entry!("Owner drink with 0g alcohol")

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Owner drink",
        "identity_kind" => "liquid",
        "portion_g" => 200,
        "portion_desc" => "one glass",
        "dish_role" => "drink",
        "nutrition_label" => nutrition_claim("total", %{"alcohol_g" => 0})
      }),
      100
    )

    initial = Mcp.Food.Pipeline.run(%{description: entry.raw_input, entry_id: entry.id})
    assert [initial_item] = initial["items"]

    assert get_in(initial_item, ["stated_nutrient_provenance", "fields", "alcohol_g", "value"]) ==
             0

    Food.persist_pipeline_items(entry.id, [initial_item])
    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Owner drink",
        "identity_kind" => "liquid",
        "portion_g" => 250,
        "portion_desc" => "one glass",
        "dish_role" => "drink"
      }),
      230
    )

    assert {:ok, refreshed} = Edit.reanalyze_entry(entry.id)
    assert [item] = refreshed["items"]
    assert item["alcohol_g"] == 0.0
    assert item["kcal"] == 575.0
    assert item["nutrition_source"] == "llm"

    assert [[^item_id, 230.0, stored_alcohol_per_100g, stored_alcohol, nil, provenance_json]] =
             rows(
               "SELECT id, kcal_per_100g, alcohol_per_100g, alcohol_g, manual_overrides, stated_nutrient_provenance FROM food_items WHERE entry_id = ?",
               [entry.id]
             )

    assert stored_alcohol_per_100g == 0
    assert stored_alcohol == 0

    provenance = Jason.decode!(provenance_json)
    assert provenance["fields"]["alcohol_g"]["authority"] == "consumed_total"
    assert provenance["fields"]["alcohol_g"]["basis"] == "total"
    assert provenance["fields"]["alcohol_g"]["stated_value"] == 0
  end

  test "nonzero total authority survives omitted reanalysis and normalizes against the fresh portion" do
    entry = entry!("Owner drink with 12mg caffeine")

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Owner drink",
        "identity_kind" => "liquid",
        "portion_g" => nil,
        "portion_desc" => nil,
        "dish_role" => "drink",
        "nutrition_label" => nutrition_claim("total", %{"caffeine_mg" => 12})
      }),
      40
    )

    initial = Mcp.Food.Pipeline.run(%{description: entry.raw_input, entry_id: entry.id})
    assert [initial_item] = initial["items"]
    Food.persist_pipeline_items(entry.id, [initial_item])

    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    assert [[12.0, nil, provenance_json]] =
             rows(
               "SELECT caffeine_mg, caffeine_per_100g, stated_nutrient_provenance FROM food_items WHERE id = ?",
               [item_id]
             )

    claim = Jason.decode!(provenance_json)["fields"]["caffeine_mg"]
    assert claim["authority"] == "consumed_total"
    assert claim["value"] == 12

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Owner drink",
        "identity_kind" => "liquid",
        "portion_g" => 240,
        "portion_desc" => "one bottle",
        "dish_role" => "drink"
      }),
      120
    )

    assert {:ok, refreshed} = Edit.reanalyze_entry(entry.id)
    assert [%{"caffeine_mg" => 12.0, "kcal" => 288.0}] = refreshed["items"]

    assert [[^item_id, 12.0, 5.0, provenance_json]] =
             rows(
               "SELECT id, caffeine_mg, caffeine_per_100g, stated_nutrient_provenance FROM food_items WHERE entry_id = ?",
               [entry.id]
             )

    assert Jason.decode!(provenance_json)["fields"]["caffeine_mg"]["basis"] == "total"

    assert {:ok, %{"item" => resized}} = Edit.update_item(%{"id" => item_id, "portion_g" => 300})
    assert resized["caffeine_mg"] == 12.0
    assert resized["caffeine_per_100g"] == 4.0
  end

  test "normalized per-serving stated authority rescales across reanalysis" do
    entry = entry!("Owner drink with 30mg caffeine per serving")

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Owner drink",
        "identity_kind" => "liquid",
        "portion_g" => 200,
        "dish_role" => "drink",
        "nutrition_label" =>
          nutrition_claim("per_serving", %{"serving_g" => 50, "caffeine_mg" => 30})
      }),
      100
    )

    initial = Mcp.Food.Pipeline.run(%{description: entry.raw_input, entry_id: entry.id})
    assert [initial_item] = initial["items"]
    Food.persist_pipeline_items(entry.id, [initial_item])

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Owner drink",
        "identity_kind" => "liquid",
        "portion_g" => 150,
        "dish_role" => "drink"
      }),
      120
    )

    assert {:ok, result} = Edit.reanalyze_entry(entry.id)
    assert [item] = result["items"]
    assert item["kcal"] == 180.0
    assert item["caffeine_mg"] == 90.0

    assert [[60.0, 90.0, provenance_json]] =
             rows(
               "SELECT caffeine_per_100g, caffeine_mg, stated_nutrient_provenance FROM food_items WHERE entry_id = ?",
               [entry.id]
             )

    claim = Jason.decode!(provenance_json)["fields"]["caffeine_mg"]
    assert claim["authority"] == "normalized_per_100g"
    assert claim["basis"] == "per_serving"
    assert claim["serving_size"] == 50
    assert claim["stated_value"] == 30
  end

  test "complete stated labels retain provenance only for explicit fields" do
    entry = entry!("Complete owner label")

    label =
      nutrition_claim("per_100g", %{
        "kcal" => 165,
        "protein_g" => 10,
        "carbs_g" => 20,
        "fat_g" => 5,
        "alcohol_g" => 0
      })

    stub_identification_with_claim(
      identified_item(%{
        "label" => "Complete owner label",
        "identity_kind" => "liquid",
        "portion_g" => 100,
        "dish_role" => "drink",
        "nutrition_label" => label
      }),
      999
    )

    pipeline = Mcp.Food.Pipeline.run(%{description: entry.raw_input, entry_id: entry.id})
    assert [item] = pipeline["items"]
    assert item["nutrition_source"] == "label"

    fields = item["stated_nutrient_provenance"]["fields"]

    assert Map.keys(fields) |> Enum.sort() ==
             ~w(alcohol_g carbs_g fat_g kcal protein_g)

    refute Map.has_key?(fields, "fiber_g")
    assert fields["alcohol_g"]["value"] == 0
  end

  @tag :tmp_dir
  test "a concurrent nutrient edit commits before reanalysis reconciles current rows", %{
    tmp_dir: tmp_dir
  } do
    instance = start_real_food_repo!(tmp_dir)
    previous = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(instance)
    on_exit(fn -> Repo.put_dynamic_repo(previous) end)

    entry = entry!("cooked rice")
    Food.persist_pipeline_items(entry.id, [resolved_item(%{"nutrition_confidence" => "low"})])
    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    parent = self()
    pause_ref = make_ref()

    editor =
      Task.async(fn ->
        Repo.put_dynamic_repo(instance)

        receive do
          {:begin_edit, ^pause_ref} ->
            Edit.update_item(%{"id" => item_id, "kcal" => 777})
        end
      end)

    handler_id = {__MODULE__, pause_ref}

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        fn _event, _measurements, metadata, _config ->
          if metadata.repo == Repo and
               String.contains?(metadata.query, "SELECT * FROM food_items WHERE id = ?") do
            :telemetry.detach(handler_id)
            send(parent, {:edit_row_read, pause_ref, self()})

            receive do
              {:resume_edit, ^pause_ref} -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    send(editor.pid, {:begin_edit, pause_ref})

    assert_receive {:edit_row_read, ^pause_ref, paused_process}, 1_000

    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, opts ->
      case opts[:task] do
        "identify" ->
          send(parent, {:reanalysis_identified, self()})

          {:ok,
           %{
             text:
               Jason.encode!(%{
                 "items" => [identified_item(%{"identity_kind" => "homemade"})]
               }),
             usage: %{},
             model: "stub/model"
           }}

        "macros" ->
          {:ok,
           %{
             text:
               Jason.encode!(%{
                 "kcal_per_100g" => 100,
                 "protein_per_100g" => 5,
                 "carbs_per_100g" => 10,
                 "fat_per_100g" => 4,
                 "sugar_per_100g" => nil,
                 "fiber_per_100g" => nil,
                 "sodium_per_100g" => nil,
                 "caffeine_per_100g" => nil,
                 "alcohol_per_100g" => nil
               }),
             usage: %{},
             model: "stub/model"
           }}
      end
    end)

    reanalysis =
      Task.async(fn ->
        Repo.put_dynamic_repo(instance)
        Edit.reanalyze_entry(entry.id)
      end)

    assert_receive {:reanalysis_identified, _reanalysis_process}, 1_000
    send(paused_process, {:resume_edit, pause_ref})

    assert {:ok, %{"item" => edited}} = Task.await(editor, 5_000)
    assert edited["id"] == item_id
    assert edited["nutrition_source"] == "manual"
    assert edited["nutrition_confidence"] == "low"
    assert edited["kcal"] == 777

    assert {:ok, result} = Task.await(reanalysis, 5_000)

    assert [preserved] = result["items"]
    assert preserved["nutrition_source"] == "manual"
    assert preserved["kcal"] == 777

    assert [[^item_id, "manual", "low", 777.0]] =
             rows(
               "SELECT id, nutrition_source, nutrition_confidence, kcal FROM food_items WHERE entry_id = ?",
               [entry.id]
             )
  end

  defp entry!(raw_input, modality \\ "text") do
    Repo.insert!(%Entry{
      logged_at: 0,
      eaten_at: 0,
      local_date: "2026-06-23",
      input_modality: modality,
      raw_input: raw_input,
      status: "needs_review"
    })
  end

  defp remember_rice! do
    Memory.put(%{
      "food_label" => "Cooked rice",
      "nutrition_source" => "manual",
      "nutrition_source_ref" => "usda:remembered",
      "per100g" => %{
        "kcal_per_100g" => 130,
        "protein_per_100g" => 2.7,
        "carbs_per_100g" => 28,
        "fat_per_100g" => 0.3
      },
      "typical_portion_g" => 200,
      "typical_portion_desc" => "1 bowl"
    })
  end

  defp remember!(label, source_ref, kcal) do
    Memory.put(%{
      "food_label" => label,
      "nutrition_source" => "manual",
      "nutrition_source_ref" => source_ref,
      "per100g" => %{
        "kcal_per_100g" => kcal,
        "protein_per_100g" => 2,
        "carbs_per_100g" => 10,
        "fat_per_100g" => 1
      },
      "typical_portion_g" => 100,
      "typical_portion_desc" => "1 serving"
    })
  end

  defp stub_off_product(barcode, product_name) do
    Application.put_env(:mcp, :off_request, fn _url, _headers ->
      {:ok, 200,
       Jason.encode!(%{
         "status" => 1,
         "product" => %{
           "code" => barcode,
           "product_name" => product_name,
           "brands" => "Example",
           "nutriments" => %{
             "energy-kcal_100g" => 100,
             "proteins_100g" => 5,
             "carbohydrates_100g" => 10,
             "fat_100g" => 4
           }
         }
       })}
    end)
  end

  defp stub_identification(items) do
    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, opts ->
      assert opts[:task] == "identify"
      {:ok, %{text: Jason.encode!(%{"items" => items}), usage: %{}, model: "stub/model"}}
    end)
  end

  defp stub_identification_with_macro_fallback(items) do
    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, opts ->
      case opts[:task] do
        "identify" ->
          {:ok,
           %{
             text: Jason.encode!(%{"items" => items}),
             usage: %{},
             model: "stub/model"
           }}

        "macros" ->
          {:ok,
           %{
             text:
               Jason.encode!(%{
                 "kcal_per_100g" => 100,
                 "protein_per_100g" => 5,
                 "carbs_per_100g" => 10,
                 "fat_per_100g" => 4,
                 "sugar_per_100g" => nil,
                 "fiber_per_100g" => nil,
                 "sodium_per_100g" => nil,
                 "caffeine_per_100g" => nil,
                 "alcohol_per_100g" => nil
               }),
             usage: %{},
             model: "stub/model"
           }}
      end
    end)
  end

  defp stub_identification_with_claim(item, kcal) do
    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, opts ->
      case opts[:task] do
        "identify" ->
          {:ok,
           %{
             text: Jason.encode!(%{"items" => [item]}),
             usage: %{},
             model: "stub/model"
           }}

        "macros" ->
          {:ok,
           %{
             text:
               Jason.encode!(%{
                 "kcal_per_100g" => kcal,
                 "protein_per_100g" => 10,
                 "carbs_per_100g" => 20,
                 "fat_per_100g" => 5,
                 "sugar_per_100g" => nil,
                 "fiber_per_100g" => nil,
                 "sodium_per_100g" => nil,
                 "water_per_100g" => 60,
                 "caffeine_per_100g" => 99,
                 "alcohol_per_100g" => 5
               }),
             usage: %{},
             model: "stub/model"
           }}
      end
    end)
  end

  defp nutrition_claim(basis, overrides) do
    Map.merge(
      %{
        "basis" => basis,
        "basis_unit" => "mass",
        "serving_g" => nil,
        "kcal" => nil,
        "protein_g" => nil,
        "carbs_g" => nil,
        "fat_g" => nil,
        "sugar_g" => nil,
        "fiber_g" => nil,
        "sodium_mg" => nil,
        "water_ml" => nil,
        "caffeine_mg" => nil,
        "alcohol_g" => nil,
        "confidence" => "high"
      },
      overrides
    )
  end

  defp identified_item(overrides) do
    Map.merge(
      %{
        "label" => "Cooked rice",
        "identity_kind" => "generic",
        "identity_confidence" => "high",
        "portion_g" => 200,
        "portion_desc" => "1 bowl",
        "portion_confidence" => "high",
        "suggested_search_terms" => ["rice"],
        "barcode_hint" => nil,
        "nutrition_label" => nil,
        "dish_role" => "main",
        "cuisine" => "other"
      },
      overrides
    )
  end

  defp resolved_item(overrides) do
    Map.merge(
      %{
        "food_label" => "Cooked rice",
        "identity_source" => "llm",
        "identity_confidence" => "high",
        "identity_kind" => "generic",
        "portion_source" => "llm",
        "portion_confidence" => "high",
        "portion_g" => 200,
        "portion_desc" => "1 bowl",
        "nutrition_source" => "usda",
        "nutrition_source_ref" => "usda:1",
        "nutrition_data_type" => "SR Legacy",
        "nutrition_match_score" => 0.9,
        "nutrition_confidence" => "high",
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 68,
          "protein_per_100g" => 2.4,
          "carbs_per_100g" => 12,
          "fat_per_100g" => 1.4
        },
        "dish_role" => "main",
        "cuisine" => "other"
      },
      overrides
    )
  end

  defp one(sql, params) do
    [[value | _] | _] = rows(sql, params)
    value
  end

  defp mark_legacy_confirmation!(item_id) do
    Repo.query!(
      "INSERT INTO item_revisions (item_id, revised_at, reason, prior_state) VALUES (?,?,?,?)",
      [item_id, 0, "correction", "{}"]
    )
  end

  defp rows(sql, params), do: Repo.query!(sql, params).rows

  defp start_real_food_repo!(tmp_dir) do
    path = Path.join(tmp_dir, "food-reanalysis-contention.db")
    initialize_wal_database!(path)
    name = Module.concat(__MODULE__, ConcurrentRepo)

    start_supervised!(
      Supervisor.child_spec(
        {Repo,
         [
           name: name,
           database: path,
           pool: DBConnection.ConnectionPool,
           pool_size: 2,
           telemetry_prefix: [:mcp, :repo],
           journal_mode: nil,
           busy_timeout: 5_000,
           migration_source: "ecto_schema_migrations",
           log: false
         ]},
        id: name
      )
    )

    migrate!(name)
    name
  end

  defp migrate!(name) do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)

    try do
      path = Application.app_dir(:mcp, "priv/repos/foodlog/migrations")
      Ecto.Migrator.run(Repo, path, :up, all: true, dynamic_repo: name, log: false)
    after
      Code.compiler_options(ignore_module_conflict: previous || false)
    end
  end

  defp initialize_wal_database!(path) do
    {:ok, database} = Exqlite.Sqlite3.open(path)

    try do
      :ok = Exqlite.Sqlite3.execute(database, "PRAGMA journal_mode=WAL")
    after
      :ok = Exqlite.Sqlite3.close(database)
    end
  end
end
