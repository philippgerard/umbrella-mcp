defmodule Mcp.FoodPersistTest do
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.Identify
  alias Mcp.Repos.Food, as: Repo
  alias Mcp.Food.Entry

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

  defp item(overrides) do
    Map.merge(
      %{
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
          "fat_per_100g" => 1.4,
          "water_per_100g" => 84
        },
        "dish_role" => "main",
        "cuisine" => "other"
      },
      overrides
    )
  end

  test "persist_pipeline_items writes items + rolls up totals; water only for liquids" do
    e = entry!(%{})

    items = [
      item(%{}),
      item(%{
        "food_label" => "Water",
        "identity_kind" => "liquid",
        "portion_g" => 250,
        "nutrients_per_100g" => %{"water_per_100g" => 100}
      })
    ]

    Food.persist_pipeline_items(e.id, items)
    Food.recalc_entry_totals(e.id)

    {:ok, entry} = Food.get_entry(e.id)
    assert length(entry["items"]) == 2
    # oatmeal: 68 kcal/100g * 200g = 136
    assert entry["kcal"] == 136.0
    # only the liquid's water counts: 100/100g * 250g = 250; the oatmeal's moisture is excluded
    assert entry["water_ml"] == 250.0
  end

  test "food item migration persists normalized water even when no portion can be consumed" do
    e = entry!(%{})

    Food.persist_pipeline_items(e.id, [
      item(%{
        "food_label" => "Unportioned drink",
        "identity_kind" => "liquid",
        "portion_g" => nil,
        "portion_desc" => nil,
        "nutrients_per_100g" => %{
          "kcal_per_100g" => 12,
          "protein_per_100g" => 0,
          "carbs_per_100g" => 3,
          "fat_per_100g" => 0,
          "water_per_100g" => 88
        }
      })
    ])

    assert [[88.0, nil]] =
             Repo.query!(
               "SELECT water_per_100g, water_ml FROM food_items WHERE entry_id = ?",
               [e.id]
             ).rows

    columns = Repo.query!("PRAGMA table_info(food_items)").rows |> Enum.map(&Enum.at(&1, 1))
    assert "water_per_100g" in columns
    assert "stated_nutrient_provenance" in columns
  end

  test "log_food short-circuits on a duplicate client_request_id (no pipeline)" do
    e = entry!(%{client_request_id: "abc123", status: "analyzed"})

    assert {:ok, res} =
             Food.log_food(%{"client_request_id" => "abc123", "description" => "ignored"})

    assert res["entry"]["id"] == e.id
    assert Map.has_key?(res, "daily_totals")
  end

  test "log_food requires a description or an image" do
    assert {:error, msg} = Food.log_food(%{"description" => "   "})
    assert msg =~ "description or an image"
  end

  test "parse_verdict sanitizes every inconsistent correction without source fallback" do
    consistent =
      Identify.parse_verdict(%{
        "consistent" => true,
        "reason" => "ok",
        "corrected_per_100g" => nil
      })

    assert consistent["consistent"] == true
    assert consistent["corrected_per_100g"] == nil

    corrected =
      Identify.parse_verdict(%{
        "consistent" => false,
        "reason" => "jam not fruit",
        "corrected_per_100g" => %{
          "kcal_per_100g" => 52,
          "protein_per_100g" => 1.2,
          "carbs_per_100g" => 12,
          "fat_per_100g" => 0.7,
          "sugar_per_100g" => 4.4,
          "fiber_per_100g" => 6.5,
          "sodium_per_100g" => 1,
          "water_per_100g" => 85,
          "caffeine_per_100g" => 0,
          "alcohol_per_100g" => 0
        }
      })

    assert corrected["consistent"] == false
    assert corrected["correction_valid"]
    assert corrected["corrected_per_100g"]["kcal_per_100g"] == 52
    assert corrected["corrected_per_100g"]["alcohol_per_100g"] == 0

    # An explicit rejection with missing core macros still produces a complete,
    # nil-filled vector. The rejected DB row is never an implicit fallback.
    no_macros =
      Identify.parse_verdict(%{
        "consistent" => false,
        "reason" => "unsure",
        "corrected_per_100g" => %{"kcal_per_100g" => nil}
      })

    assert no_macros["corrected_per_100g"]["kcal_per_100g"] == nil
    assert no_macros["corrected_per_100g"]["alcohol_per_100g"] == nil
    refute no_macros["correction_valid"]

    negative =
      Identify.parse_verdict(%{
        "consistent" => false,
        "reason" => "invalid optional nutrient",
        "corrected_per_100g" =>
          corrected["corrected_per_100g"]
          |> Map.put("caffeine_per_100g", -1)
      })

    refute negative["correction_valid"]
    assert negative["corrected_per_100g"]["caffeine_per_100g"] == nil
  end
end
