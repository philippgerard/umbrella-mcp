defmodule Mcp.FoodEditTest do
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Edit, Memory, Entry}
  alias Mcp.Repos.Food, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp entry!(attrs) do
    Repo.insert!(
      struct(
        %Entry{
          logged_at: 0,
          eaten_at: 0,
          local_date: "2026-06-23",
          input_modality: "text",
          status: "unanalyzed"
        },
        attrs
      )
    )
  end

  defp add_item(entry_id, overrides \\ %{}) do
    base = %{
      "food_label" => "Oatmeal",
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
    }

    Food.persist_pipeline_items(entry_id, [Map.merge(base, overrides)])
    Food.recalc_entry_totals(entry_id)
    one("SELECT id FROM food_items WHERE entry_id = ? ORDER BY id DESC LIMIT 1", [entry_id])
  end

  defp one(sql, params) do
    %{rows: [[v | _] | _]} = Repo.query!(sql, params)
    v
  end

  defp item_field(id, col), do: one("SELECT #{col} FROM food_items WHERE id = ?", [id])

  defp item_snapshot(id) do
    %{rows: [row], columns: columns} = Repo.query!("SELECT * FROM food_items WHERE id = ?", [id])
    columns |> Enum.zip(row) |> Map.new()
  end

  test "update_entry edits meal_type + re-derives local_date from eaten_at" do
    e = entry!(%{local_date: "2026-06-23"})
    # 2026-01-15T12:00:00Z = 1768478400000 ms (well inside a single Berlin day)
    {:ok, res} =
      Edit.update_entry(%{"id" => e.id, "meal_type" => "lunch", "eaten_at" => 1_768_478_400_000})

    assert res["meal_type"] == "lunch"
    assert res["local_date"] == "2026-01-15"
  end

  test "update_entry with no fields is an error" do
    e = entry!(%{})
    assert {:error, msg} = Edit.update_entry(%{"id" => e.id})
    assert msg =~ "No fields"
  end

  test "update_item portion-only edit rescales derived macros from per-100g; source unchanged" do
    e = entry!(%{})
    id = add_item(e.id)
    assert item_field(id, "kcal") == 136.0

    {:ok, %{"item" => after_row}} = Edit.update_item(%{"id" => id, "portion_g" => 100})
    # 68 kcal/100g * 100g = 68
    assert after_row["kcal"] == 68.0
    assert after_row["protein_g"] == 2.4
    assert after_row["nutrition_source"] == "usda"
    assert after_row["portion_source"] == "manual"
    assert after_row["portion_confidence"] == "high"
    assert Jason.decode!(after_row["manual_overrides"]) == ["portion_g"]
    # entry totals followed the rescale
    assert one("SELECT total_kcal FROM food_entries WHERE id = ?", [e.id]) == 68.0
  end

  test "update_item records a label-only correction as authoritative" do
    e = entry!(%{})
    id = add_item(e.id)

    {:ok, %{"item" => row}} = Edit.update_item(%{"id" => id, "food_label" => "My oats"})

    assert row["food_label"] == "My oats"
    assert row["nutrition_source"] == "usda"
    assert row["identity_source"] == "manual"
    assert row["identity_confidence"] == "high"
    assert Jason.decode!(row["manual_overrides"]) == ["food_label"]
  end

  test "update_item records one authoritative nutrient without learning untouched barcode values" do
    e = entry!(%{})
    id = add_item(e.id, %{"identity_source" => "barcode"})

    {:ok, %{"item" => after_row}} = Edit.update_item(%{"id" => id, "kcal" => 999})
    assert after_row["kcal"] == 999
    assert after_row["nutrition_source"] == "manual"
    assert after_row["nutrition_confidence"] == "high"
    assert Jason.decode!(after_row["manual_overrides"]) == ["kcal"]

    # The exact field is normalized for later scaling, but the untouched barcode
    # vector is not promoted into owner-confirmed food memory.
    assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [id]) == 1
    assert item_field(id, "kcal_per_100g") == 499.5
    assert Memory.get("Oatmeal") == nil
  end

  test "one edit makes every explicitly corrected dimension owner-authoritative" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "identity_confidence" => "low",
        "portion_confidence" => "low",
        "nutrition_confidence" => "low"
      })

    assert {:ok, %{"item" => edited}} =
             Edit.update_item(%{
               "id" => item,
               "food_label" => "Owner oats",
               "portion_g" => 250,
               "kcal" => 300,
               "protein_g" => 8,
               "carbs_g" => 45,
               "fat_g" => 10
             })

    assert edited["identity_source"] == "manual"
    assert edited["identity_confidence"] == "high"
    assert edited["portion_source"] == "manual"
    assert edited["portion_confidence"] == "high"
    assert edited["nutrition_source"] == "manual"
    assert edited["nutrition_confidence"] == "high"
    assert edited["portion_g"] == 250.0
    assert edited["kcal"] == 300

    assert Jason.decode!(edited["manual_overrides"]) == [
             "food_label",
             "portion_g",
             "kcal",
             "protein_g",
             "carbs_g",
             "fat_g"
           ]

    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "analyzed"
  end

  test "confirm_item pins the item manual and remembers it" do
    e = entry!(%{status: "needs_review", status_reason: "owner review required"})

    id =
      add_item(e.id, %{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => nil,
        "nutrition_confidence" => "low"
      })

    {:ok, %{"item" => after_row}} = Edit.confirm_item(id)
    assert after_row["nutrition_source"] == "manual"
    assert after_row["nutrition_confidence"] == "high"
    assert Memory.get("Oatmeal") != nil
    assert one("SELECT status FROM food_entries WHERE id = ?", [e.id]) == "analyzed"
    assert one("SELECT status_reason FROM food_entries WHERE id = ?", [e.id]) == nil
  end

  test "invalid manual quantities fail before journalling or changing item, totals, status, or memory" do
    entry = entry!(%{status: "needs_review", status_reason: "owner review required"})
    item = add_item(entry.id, %{"nutrition_confidence" => "low"})
    before_item = item_snapshot(item)
    before_totals = one("SELECT total_kcal FROM food_entries WHERE id = ?", [entry.id])

    for invalid <- [
          %{"portion_g" => 0},
          %{"portion_g" => -100},
          %{"portion_g" => 100_001},
          %{"kcal" => -1},
          %{"kcal" => 950_001},
          %{"alcohol_g" => -0.1},
          %{"caffeine_mg" => 100_000_001}
        ] do
      assert {:error, message} = Edit.update_item(Map.put(invalid, "id", item))
      assert message =~ "Invalid item quantity"
      assert item_snapshot(item) == before_item
      assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [item]) == 0
      assert one("SELECT total_kcal FROM food_entries WHERE id = ?", [entry.id]) == before_totals
      assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"

      assert one("SELECT status_reason FROM food_entries WHERE id = ?", [entry.id]) ==
               "owner review required"

      assert Memory.get("Oatmeal") == nil
    end
  end

  test "numeric zero is accepted without a portion but cannot promote a legacy invalid portion" do
    entry = entry!(%{status: "needs_review"})
    no_portion = add_item(entry.id, %{"portion_g" => nil, "nutrition_confidence" => "low"})

    assert {:ok, %{"item" => row}} =
             Edit.update_item(%{"id" => no_portion, "alcohol_g" => 0})

    assert row["alcohol_g"] == 0.0
    assert row["alcohol_per_100g"] == 0.0

    invalid_portion = add_item(entry.id, %{"nutrition_confidence" => "low"})
    Repo.query!("UPDATE food_items SET portion_g = 0 WHERE id = ?", [invalid_portion])
    before = item_snapshot(invalid_portion)

    assert {:error, message} =
             Edit.update_item(%{"id" => invalid_portion, "alcohol_g" => 0})

    assert message =~ "Invalid item quantity"
    assert item_snapshot(invalid_portion) == before
    assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [invalid_portion]) == 0
  end

  test "a memory identity conflict rolls update and confirmation back atomically" do
    assert :ok =
             Memory.put(%{
               "food_label" => "Safe oats",
               "nutrition_source" => "manual",
               "per100g" => %{"kcal_per_100g" => 10},
               "typical_portion_g" => 100
             })

    # Simulate a malformed legacy/corrupt row occupying a canonical key. The
    # memory layer rejects replacement because the stored original label is not
    # canonically equivalent to the key.
    Repo.query!(
      "UPDATE food_memory SET food_label = 'Different food' WHERE normalized_label = ?",
      [
        Memory.normalize_label("Safe oats")
      ]
    )

    update_entry = entry!(%{status: "needs_review", status_reason: "pending"})
    update_item = add_item(update_entry.id, %{"food_label" => "Safe oats"})
    update_before = item_snapshot(update_item)
    update_total = one("SELECT total_kcal FROM food_entries WHERE id = ?", [update_entry.id])

    assert {:error, "Food memory identity conflict; no changes were applied."} =
             Edit.update_item(%{
               "id" => update_item,
               "kcal" => 300,
               "protein_g" => 8,
               "carbs_g" => 45,
               "fat_g" => 10
             })

    assert item_snapshot(update_item) == update_before
    assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [update_item]) == 0

    assert one("SELECT total_kcal FROM food_entries WHERE id = ?", [update_entry.id]) ==
             update_total

    assert one("SELECT status FROM food_entries WHERE id = ?", [update_entry.id]) ==
             "needs_review"

    confirm_entry = entry!(%{status: "needs_review", status_reason: "pending"})
    confirm_item = add_item(confirm_entry.id, %{"food_label" => "Safe oats"})
    confirm_before = item_snapshot(confirm_item)

    assert {:error, "Food memory identity conflict; no changes were applied."} =
             Edit.confirm_item(confirm_item)

    assert item_snapshot(confirm_item) == confirm_before
    assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [confirm_item]) == 0

    assert one("SELECT status FROM food_entries WHERE id = ?", [confirm_entry.id]) ==
             "needs_review"

    assert one("SELECT status_reason FROM food_entries WHERE id = ?", [confirm_entry.id]) ==
             "pending"
  end

  test "a food-memory upsert exception rolls the confirming transaction back" do
    entry = entry!(%{status: "needs_review", status_reason: "pending"})
    item = add_item(entry.id, %{"food_label" => "Trigger oats", "nutrition_confidence" => "low"})
    before = item_snapshot(item)
    before_total = one("SELECT total_kcal FROM food_entries WHERE id = ?", [entry.id])

    Repo.query!("""
    CREATE TRIGGER reject_test_food_memory
    BEFORE INSERT ON food_memory
    BEGIN
      SELECT RAISE(ABORT, 'forced food-memory failure');
    END
    """)

    try do
      assert {:error, "Item confirmation could not be saved; no changes were applied."} =
               Edit.confirm_item(item)

      assert item_snapshot(item) == before
      assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [item]) == 0
      assert one("SELECT total_kcal FROM food_entries WHERE id = ?", [entry.id]) == before_total
      assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
      assert one("SELECT status_reason FROM food_entries WHERE id = ?", [entry.id]) == "pending"
      assert Memory.get("Trigger oats") == nil
    after
      Repo.query!("DROP TRIGGER IF EXISTS reject_test_food_memory")
    end
  end

  test "owner correction resolves only the last item review and never clears partial work" do
    pending = entry!(%{status: "needs_review"})
    first = add_item(pending.id, %{"nutrition_confidence" => "low"})
    second = add_item(pending.id, %{"food_label" => "Banana", "nutrition_confidence" => "low"})

    assert {:ok, _} =
             Edit.update_item(%{
               "id" => first,
               "kcal" => 150,
               "protein_g" => 4,
               "carbs_g" => 25,
               "fat_g" => 3
             })

    assert one("SELECT status FROM food_entries WHERE id = ?", [pending.id]) == "needs_review"

    assert {:ok, _} = Edit.confirm_item(second)
    assert one("SELECT status FROM food_entries WHERE id = ?", [pending.id]) == "analyzed"

    partial = entry!(%{status: "partial", status_reason: "one item failed"})
    partial_item = add_item(partial.id, %{"nutrition_confidence" => "low"})

    assert {:ok, _} = Edit.confirm_item(partial_item)
    assert one("SELECT status FROM food_entries WHERE id = ?", [partial.id]) == "partial"

    assert one("SELECT status_reason FROM food_entries WHERE id = ?", [partial.id]) ==
             "one item failed"
  end

  test "legacy medium-confidence verifier corrections require explicit confirmation" do
    entry = entry!(%{status: "needs_review"})
    authoritative = add_item(entry.id, %{"identity_source" => "barcode"})

    legacy =
      add_item(entry.id, %{
        "food_label" => "Legacy correction",
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:123",
        "nutrition_confidence" => "medium"
      })

    assert {:ok, _} = Edit.update_item(%{"id" => authoritative, "notes" => "checked"})
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"

    assert {:ok, %{"entry_deleted" => false}} = Edit.delete_item(authoritative)
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"

    assert {:ok, _} = Edit.confirm_item(legacy)
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "analyzed"
  end

  test "editing one nutrient does not bless the untouched fields of an LLM vector" do
    entry = entry!(%{status: "needs_review", status_reason: "owner review required"})

    item =
      add_item(entry.id, %{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:123",
        "nutrition_confidence" => "low"
      })

    assert {:ok, %{"item" => edited}} = Edit.update_item(%{"id" => item, "alcohol_g" => 0})
    assert edited["nutrition_source"] == "manual"
    assert edited["nutrition_confidence"] == "low"
    assert Jason.decode!(edited["manual_overrides"]) == ["alcohol_g"]
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil

    assert {:ok, %{"item" => confirmed}} = Edit.confirm_item(item)
    assert confirmed["nutrition_confidence"] == "high"

    assert Enum.sort(Jason.decode!(confirmed["manual_overrides"])) ==
             Enum.sort(["alcohol_g", "__confirmed_nutrition_vector__"])

    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "analyzed"
  end

  test "editing one nutrient does not bless an unconfirmed fuzzy provider vector" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "nutrition_source" => "ciqual",
        "nutrition_source_ref" => "ciqual:123",
        "nutrition_confidence" => "low"
      })

    assert {:ok, %{"item" => edited}} = Edit.update_item(%{"id" => item, "alcohol_g" => 0})
    assert edited["nutrition_source"] == "manual"
    assert edited["nutrition_confidence"] == "low"
    assert Jason.decode!(edited["manual_overrides"]) == ["alcohol_g"]
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil
  end

  test "legacy high-confidence fuzzy rows remain unconfirmed while barcodes stay authoritative" do
    fuzzy_entry = entry!(%{status: "needs_review"})
    fuzzy = add_item(fuzzy_entry.id, %{"nutrition_confidence" => "high"})

    assert {:ok, %{"item" => fuzzy_edit}} =
             Edit.update_item(%{"id" => fuzzy, "alcohol_g" => 0})

    assert fuzzy_edit["nutrition_confidence"] == "low"
    assert one("SELECT status FROM food_entries WHERE id = ?", [fuzzy_entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil

    barcode_entry = entry!(%{status: "needs_review"})

    barcode =
      add_item(barcode_entry.id, %{
        "food_label" => "Barcode oats",
        "identity_source" => "barcode",
        "nutrition_confidence" => "high"
      })

    assert {:ok, %{"item" => barcode_edit}} =
             Edit.update_item(%{"id" => barcode, "alcohol_g" => 0})

    assert barcode_edit["nutrition_confidence"] == "high"
    assert Memory.get("Barcode oats") == nil
  end

  test "a combined portion and nutrient edit rescales but does not bless untouched estimates" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "portion_g" => nil,
        "nutrition_source" => "ciqual",
        "nutrition_source_ref" => "ciqual:123",
        "nutrition_confidence" => "low"
      })

    assert {:ok, %{"item" => edited}} =
             Edit.update_item(%{"id" => item, "portion_g" => 250, "alcohol_g" => 0})

    assert edited["portion_g"] == 250.0
    assert edited["kcal"] == 170.0
    assert edited["protein_g"] == 6.0
    assert edited["carbs_g"] == 30.0
    assert edited["fat_g"] == 3.5
    assert edited["alcohol_g"] == 0.0
    assert edited["nutrition_source"] == "manual"
    assert edited["nutrition_confidence"] == "low"
    assert Jason.decode!(edited["manual_overrides"]) == ["portion_g", "alcohol_g"]
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil
  end

  test "a later portion edit rescales untouched estimates around an earlier partial override" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "portion_g" => 100,
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:123",
        "nutrition_confidence" => "low"
      })

    assert {:ok, %{"item" => partial}} =
             Edit.update_item(%{"id" => item, "alcohol_g" => 0})

    assert partial["nutrition_confidence"] == "low"
    assert partial["kcal"] == 68.0

    assert {:ok, %{"item" => resized}} = Edit.update_item(%{"id" => item, "portion_g" => 250})
    assert resized["kcal"] == 170.0
    assert resized["protein_g"] == 6.0
    assert resized["carbs_g"] == 30.0
    assert resized["fat_g"] == 3.5
    assert resized["alcohol_g"] == 0.0
    assert resized["nutrition_confidence"] == "low"
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil
  end

  test "confirm_item refuses an empty rejected correction vector" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:123",
        "nutrition_confidence" => "low",
        "nutrients_per_100g" => %{}
      })

    assert {:error, message} = Edit.confirm_item(item)
    assert message =~ "no usable nutrient vector"
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil
  end

  test "one stated zero cannot promote an otherwise empty rejected correction" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm-corrected-from:ciqual:123",
        "nutrition_confidence" => "low",
        "nutrients_per_100g" => %{}
      })

    assert {:ok, %{"item" => edited}} = Edit.update_item(%{"id" => item, "alcohol_g" => 0})
    assert edited["alcohol_g"] == 0.0
    assert edited["nutrition_confidence"] == "low"
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
    assert Memory.get("Oatmeal") == nil
  end

  test "delete_item removes one item and recalcs; deletes the entry when it empties" do
    e = entry!(%{})
    a = add_item(e.id)
    b = add_item(e.id, %{"food_label" => "Banana"})

    {:ok, res} = Edit.delete_item(a)
    assert res == %{"deleted" => 1, "entry_deleted" => false}
    assert one("SELECT COUNT(*) FROM food_items WHERE entry_id = ?", [e.id]) == 1

    {:ok, res2} = Edit.delete_item(b)
    assert res2["entry_deleted"] == true
    assert Repo.get(Entry, e.id) == nil
  end

  test "deleting the last review-required row closes only a needs-review entry" do
    entry = entry!(%{status: "needs_review"})
    _authoritative = add_item(entry.id, %{"identity_source" => "barcode"})

    pending =
      add_item(entry.id, %{"food_label" => "Unknown side", "nutrition_confidence" => "low"})

    assert {:ok, %{"entry_deleted" => false}} = Edit.delete_item(pending)
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "analyzed"

    partial = entry!(%{status: "partial", status_reason: "one item failed"})
    _remaining = add_item(partial.id)
    pending_partial = add_item(partial.id, %{"nutrition_confidence" => "low"})

    assert {:ok, %{"entry_deleted" => false}} = Edit.delete_item(pending_partial)
    assert one("SELECT status FROM food_entries WHERE id = ?", [partial.id]) == "partial"
  end

  test "owner confirmation cannot hide a still-low portion confidence" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "identity_source" => "barcode",
        "portion_confidence" => "low",
        "nutrition_source" => "off",
        "nutrition_confidence" => "high"
      })

    assert {:ok, _} = Edit.confirm_item(item)
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
  end

  test "editing only a portion description does not bless an unknown numeric portion" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "identity_source" => "barcode",
        "portion_g" => nil,
        "portion_desc" => nil,
        "portion_confidence" => "low"
      })

    assert {:ok, %{"item" => edited}} =
             Edit.update_item(%{"id" => item, "portion_desc" => "one bottle"})

    assert edited["portion_desc"] == "one bottle"
    assert edited["portion_source"] == "manual"
    assert edited["portion_confidence"] == "low"
    assert edited["portion_g"] == nil
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "needs_review"
  end

  test "a later numeric portion scales a confirmed per-100g-only vector" do
    entry = entry!(%{status: "needs_review"})

    item =
      add_item(entry.id, %{
        "portion_g" => nil,
        "portion_desc" => nil,
        "nutrition_source" => "llm",
        "nutrition_source_ref" => "llm:model-a",
        "nutrition_confidence" => "low"
      })

    assert {:ok, %{"item" => confirmed}} = Edit.confirm_item(item)
    assert confirmed["kcal"] == nil
    assert confirmed["kcal_per_100g"] == 68.0

    assert {:ok, %{"item" => resized}} = Edit.update_item(%{"id" => item, "portion_g" => 250})
    assert resized["portion_g"] == 250.0
    assert resized["kcal"] == 170.0
    assert resized["protein_g"] == 6.0
    assert resized["carbs_g"] == 30.0
    assert resized["fat_g"] == 3.5
    assert resized["nutrition_source"] == "manual"
    assert resized["nutrition_confidence"] == "high"
    assert one("SELECT status FROM food_entries WHERE id = ?", [entry.id]) == "analyzed"
  end

  test "delete_entry removes the entry and all its items" do
    e = entry!(%{})
    add_item(e.id)
    add_item(e.id, %{"food_label" => "Banana"})

    {:ok, %{"deleted" => 1}} = Edit.delete_entry(e.id)
    assert Repo.get(Entry, e.id) == nil
    assert one("SELECT COUNT(*) FROM food_items WHERE entry_id = ?", [e.id]) == 0
  end

  test "get_needs_review lists only flagged entries, newest first" do
    entry!(%{status: "analyzed", eaten_at: 1})
    nr = entry!(%{status: "needs_review", eaten_at: 2})
    fa = entry!(%{status: "failed", eaten_at: 3})

    ids = Food.get_needs_review() |> Enum.map(& &1["id"])
    assert ids == [fa.id, nr.id]
  end

  test "reanalyze_entry refuses non-reanalyzable modalities and unreadable images" do
    s = entry!(%{input_modality: "structured", status: "analyzed"})
    assert {:error, msg} = Edit.reanalyze_entry(s.id)
    assert msg =~ "Cannot reanalyze"

    img =
      entry!(%{
        input_modality: "image",
        image_storage: "local",
        image_local_path: "2026-01/missing.jpg"
      })

    assert {:error, msg2} = Edit.reanalyze_entry(img.id)
    assert msg2 =~ "Failed to read local image"

    assert {:error, msg3} = Edit.reanalyze_entry(999_999)
    assert msg3 =~ "Entry not found"
  end
end
