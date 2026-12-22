defmodule Mcp.FoodTest do
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Repos.Food, as: Repo
  alias Mcp.Food.{Entry, Item, Goal, Weight, Profile}

  @date "2026-06-23"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp entry!(attrs) do
    Repo.insert!(
      struct(
        %Entry{
          logged_at: 1_780_000_000,
          eaten_at: 1_780_000_000,
          local_date: @date,
          input_modality: "text",
          status: "analyzed"
        },
        attrs
      )
    )
  end

  describe "storage_stats/0" do
    test "counts only photos still stored on the local volume" do
      entry!(%{image_storage: "local", image_bytes: 1_024})
      entry!(%{image_storage: "local", image_bytes: 2_048})
      entry!(%{image_storage: "local", image_bytes: nil})
      entry!(%{image_storage: "archived", image_bytes: 4_096})
      entry!(%{})

      assert Food.storage_stats() == %{files: 3, bytes: 3_072}
    end
  end

  describe "day_summary" do
    test "sums the day's entries, attaches the active goal + remaining" do
      entry!(
        meal_type: "breakfast",
        total_kcal: 400.0,
        total_protein_g: 20.0,
        total_water_ml: 250.0
      )

      entry!(meal_type: "lunch", total_kcal: 600.0, total_protein_g: 40.0, total_water_ml: 300.0)

      Repo.insert!(%Goal{
        effective_from: "2026-01-01",
        daily_kcal: 2000.0,
        daily_protein_g: 150.0,
        daily_carbs_g: 200.0,
        daily_fat_g: 60.0,
        daily_water_ml: 2500.0,
        created_at: 1_780_000_000
      })

      s = Food.day_summary(@date)
      assert s["date"] == @date
      assert s["entries"] == 2
      assert s["totals"]["kcal"] == 1000.0
      assert s["totals"]["protein_g"] == 60.0
      assert s["goals"]["daily_kcal"] == 2000.0
      assert s["remaining"]["kcal"] == 1000.0
      assert s["remaining"]["water_ml"] == 1950.0
    end

    test "empty day yields zeroed totals and no goal block when none set" do
      s = Food.day_summary("2020-01-01")
      assert s["entries"] == 0
      assert s["totals"]["kcal"] == 0.0
      refute Map.has_key?(s, "goals")
      refute Map.has_key?(s, "remaining")
    end
  end

  describe "entries" do
    test "list_entries by date + get_entry with items" do
      e = entry!(meal_type: "dinner", total_kcal: 700.0, notes: "pasta night")

      Repo.insert!(%Item{
        entry_id: e.id,
        position: 0,
        food_label: "Spaghetti",
        identity_source: "llm",
        portion_source: "llm",
        nutrition_source: "ciqual",
        dish_role: "main",
        portion_g: 300.0,
        kcal: 450.0,
        protein_g: 15.0
      })

      [listed] = Food.list_entries(%{date: @date})
      assert listed["id"] == e.id
      assert listed["kcal"] == 700.0

      assert {:ok, full} = Food.get_entry(e.id)
      assert full["notes"] == "pasta night"
      assert [%{"food_label" => "Spaghetti", "kcal" => 450.0}] = full["items"]
    end

    test "get_entry on a missing id errors" do
      assert {:error, _} = Food.get_entry(999_999)
    end
  end

  describe "goals / weight / profile" do
    test "latest goal wins by effective_from" do
      Repo.insert!(%Goal{
        effective_from: "2025-01-01",
        daily_kcal: 1800.0,
        daily_protein_g: 1.0,
        daily_carbs_g: 1.0,
        daily_fat_g: 1.0,
        created_at: 1
      })

      Repo.insert!(%Goal{
        effective_from: "2026-06-01",
        daily_kcal: 2100.0,
        daily_protein_g: 1.0,
        daily_carbs_g: 1.0,
        daily_fat_g: 1.0,
        created_at: 2
      })

      assert Food.goals()["daily_kcal"] == 2100.0
    end

    test "weight history newest first" do
      Repo.insert!(%Weight{
        logged_at: 1,
        local_date: "2026-06-20",
        weight_kg: 80.0,
        source: "withings"
      })

      Repo.insert!(%Weight{
        logged_at: 2,
        local_date: "2026-06-22",
        weight_kg: 79.5,
        source: "manual"
      })

      [first | _] = Food.weight_history(%{})
      assert first["local_date"] == "2026-06-22"
      assert first["weight_kg"] == 79.5
    end

    test "user profile single row" do
      Repo.insert!(%Profile{
        id: 1,
        height_cm: 180.0,
        sex: "male",
        activity_level: "moderate",
        updated_at: 1
      })

      assert Food.user_profile()["height_cm"] == 180.0
      assert Food.user_profile()["sex"] == "male"
    end
  end

  describe "writes" do
    test "log_weight once ok, twice same day conflicts" do
      ts = 1_780_000_000_000
      assert {:ok, %{"local_date" => _}} = Food.log_weight(80.0, %{logged_at: ts})
      assert {:error, msg} = Food.log_weight(79.0, %{logged_at: ts})
      assert msg =~ "Already logged"
      assert [%{"weight_kg" => 80.0}] = Food.weight_history(%{})
    end

    test "log_water creates a structured Water entry + returns the day summary" do
      {:ok, res} = Food.log_water(500, %{})
      assert res["daily_totals"]["totals"]["water_ml"] == 500.0

      [e] = Food.list_entries(%{date: Food.today_local_date()})
      assert e["input_modality"] == "structured"
      assert e["water_ml"] == 500.0

      {:ok, full} = Food.get_entry(e["id"])
      assert [%{"food_label" => "Water", "water_ml" => 500.0}] = full["items"]
    end

    test "log_water is idempotent on client_request_id" do
      {:ok, _} = Food.log_water(300, %{client_request_id: "w1"})
      {:ok, _} = Food.log_water(300, %{client_request_id: "w1"})
      assert length(Food.list_entries(%{date: Food.today_local_date(), limit: 200})) == 1
    end

    test "set_goals versions; active_goal respects effective_from <= date" do
      {:ok, _} =
        Food.set_goals(%{
          "daily_kcal" => 2000,
          "daily_protein_g" => 150,
          "daily_carbs_g" => 200,
          "daily_fat_g" => 60,
          "effective_from" => "2026-06-01"
        })

      {:ok, _} =
        Food.set_goals(%{
          "daily_kcal" => 2200,
          "daily_protein_g" => 1,
          "daily_carbs_g" => 1,
          "daily_fat_g" => 1,
          "effective_from" => "2999-01-01"
        })

      # the future-dated goal is NOT active on 2026-06-15
      assert Food.active_goal("2026-06-15").daily_kcal == 2000.0
    end

    test "set_user_profile upsert merges omitted fields" do
      {:ok, _} = Food.set_user_profile(%{"height_cm" => 180, "sex" => "male"})
      {:ok, p} = Food.set_user_profile(%{"activity_level" => "moderate"})
      assert p["height_cm"] == 180.0
      assert p["sex"] == "male"
      assert p["activity_level"] == "moderate"
    end
  end
end
