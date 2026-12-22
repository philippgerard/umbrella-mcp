defmodule Mcp.FoodActivityAdjustmentTest do
  @moduledoc """
  The workout eat-back: the pure formula (`Mcp.Food.ActivityAdjustment`,
  TS-parity + the cap), and its day-summary integration through the
  `:food_activity_source` seam (adjusted goals/remaining on workout days,
  compact none on rest days, an unavailable marker when the health read
  crashes, and the suite-wide `:disabled` default adding nothing).
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Food
  alias Mcp.Food.ActivityAdjustment
  alias Mcp.Food.{Entry, Goal}
  alias Mcp.Repos.Food, as: Repo
  alias Mcp.Tools.GetContext

  @date "2026-06-23"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Application.delete_env(:mcp, :food_eatback_cap_kcal)
      # restore the suite-wide default (config/test.exs sets :disabled)
      Application.put_env(:mcp, :food_activity_source, :disabled)
    end)

    :ok
  end

  defp by_kind(entries),
    do:
      Map.new(entries, fn {kind, min, kcal} ->
        {kind, %{"minutes" => min, "active_kcal" => kcal}}
      end)

  defp source(by_kind_map) do
    summary = %{"activity" => %{"by_kind" => by_kind_map}}
    Application.put_env(:mcp, :food_activity_source, fn _date -> summary end)
  end

  # ── the pure formula ─────────────────────────────────────────────────────────

  describe "compute/1" do
    test "training kinds earn 60% of net burn; NEAT kinds never count" do
      adj =
        ActivityAdjustment.compute(
          by_kind([{"strength", 60, 400}, {"hiit", 30, 300}, {"walking", 100, 200}])
        )

      # net = (400+300) - 1.3*(60+30) = 583; eat-back = round(583*0.6) = 350
      assert adj["kcal"] == 350
      # protein = 60min strength * 20/h + 30min hiit * 15/h = 27.5 -> 28
      assert adj["protein_g"] == 28
      # carbs = 350 * 0.5 / 4 = 43.75 -> 44
      assert adj["carbs_g"] == 44
      assert adj["fat_g"] == 0
      assert adj["source"] == "workouts"
      # the explanation inputs: training-only, walking excluded
      assert adj["training_kcal"] == 700
      assert adj["training_minutes"] == 90
      assert Map.keys(adj["by_kind"]) |> Enum.sort() == ["hiit", "strength"]
      refute Map.has_key?(adj, "capped")

      # the excluded activity is echoed so agents can explain the gap between
      # the health total and what earned
      assert adj["non_training_kcal"] == 200
      assert adj["non_training_kinds"] == ["walking"]
    end

    test "cardio_steady earns kcal but no protein bonus" do
      adj = ActivityAdjustment.compute(by_kind([{"cardio_steady", 60, 500}]))

      # net = 500 - 78 = 422; eat-back = round(253.2) = 253
      assert adj["kcal"] == 253
      assert adj["protein_g"] == 0
      assert adj["source"] == "workouts"
    end

    test "an empty day adjusts nothing, compactly" do
      assert ActivityAdjustment.compute(%{}) ==
               %{"kcal" => 0, "protein_g" => 0, "carbs_g" => 0, "fat_g" => 0, "source" => "none"}
    end

    test "a NEAT-only day adjusts nothing but says WHY (the excluded activity)" do
      adj = ActivityAdjustment.compute(by_kind([{"walking", 90, 300}, {"mobility", 30, 50}]))

      assert adj["source"] == "none"
      assert adj["kcal"] == 0
      # without this echo a zero on an active day reads as a broken health
      # link and agents mis-explain it
      assert adj["non_training_kcal"] == 350
      assert adj["non_training_kinds"] == ["mobility", "walking"]
    end

    test "training minutes WITHOUT an energy figure adjust nothing (data absence)" do
      zero = ActivityAdjustment.compute(by_kind([{"strength", 60, 0}]))
      assert zero["source"] == "none"
      assert zero["kcal"] == 0
      assert zero["protein_g"] == 0
    end

    test "the eat-back is capped and the cap is flagged, carbs derive from the capped value" do
      Application.put_env(:mcp, :food_eatback_cap_kcal, 100)

      adj = ActivityAdjustment.compute(by_kind([{"strength", 60, 400}]))

      # raw = round((400 - 78) * 0.6) = 193 -> capped to 100
      assert adj["kcal"] == 100
      assert adj["capped"] == true
      assert adj["carbs_g"] == round(100 * 0.5 / 4)
      # protein is time-based, not kcal-based: uncapped
      assert adj["protein_g"] == 20
    end
  end

  # ── the goal-proposal double-count warning ───────────────────────────────────

  test "compute_target_goals warns that high activity levels double-count the eat-back" do
    inputs = %{
      weight_kg: 80.0,
      height_cm: 180.0,
      age_years: 40,
      sex: "male",
      activity_level: "very_active",
      weekly_loss_kg: 0.0
    }

    p = Mcp.Food.Goals.compute_target_goals(inputs)
    assert Enum.any?(p["warnings"], &(&1 =~ "eat-back"))

    p2 = Mcp.Food.Goals.compute_target_goals(%{inputs | activity_level: "moderate"})
    refute Enum.any?(p2["warnings"], &(&1 =~ "eat-back"))
  end

  # ── day-summary integration (via the seam) ───────────────────────────────────

  describe "day_summary integration" do
    defp goal! do
      Repo.insert!(%Goal{
        effective_from: "2026-01-01",
        daily_kcal: 2000.0,
        daily_protein_g: 150.0,
        daily_carbs_g: 200.0,
        daily_fat_g: 70.0,
        created_at: 1_780_000_000
      })
    end

    defp entry! do
      Repo.insert!(%Entry{
        logged_at: 1_780_000_000,
        eaten_at: 1_780_000_000,
        local_date: @date,
        input_modality: "text",
        status: "analyzed",
        meal_type: "lunch",
        total_kcal: 1000.0,
        total_protein_g: 60.0
      })
    end

    test "a workout day layers adjusted goals/remaining on the unchanged base" do
      goal!()
      entry!()
      source(by_kind([{"strength", 60, 400}]))

      s = Food.day_summary(@date)

      # base views untouched
      assert s["goals"]["daily_kcal"] == 2000.0
      assert s["remaining"]["kcal"] == 1000.0

      # adjustment: net = 400 - 78 = 322; eat-back = round(193.2) = 193
      assert s["activity_adjustment"]["kcal"] == 193
      assert s["activity_adjustment"]["protein_g"] == 20
      assert s["activity_adjustment"]["source"] == "workouts"

      assert s["adjusted_goals"]["daily_kcal"] == 2193.0
      assert s["adjusted_goals"]["daily_protein_g"] == 170.0
      assert s["adjusted_remaining"]["kcal"] == 1193.0
      assert s["adjusted_remaining"]["protein_g"] == 110.0
      refute Map.has_key?(s, "activity_adjustment_unavailable")
    end

    test "a rest day carries the compact none-adjustment and no adjusted views" do
      goal!()
      source(%{})

      s = Food.day_summary(@date)

      assert s["activity_adjustment"]["source"] == "none"
      refute Map.has_key?(s, "adjusted_goals")
      refute Map.has_key?(s, "adjusted_remaining")
    end

    test "a workout day WITHOUT a goal shows the adjustment but nothing to adjust" do
      source(by_kind([{"hiit", 30, 300}]))

      s = Food.day_summary(@date)

      assert s["activity_adjustment"]["source"] == "workouts"
      refute Map.has_key?(s, "adjusted_goals")
      refute Map.has_key?(s, "adjusted_remaining")
    end

    test "a crashing health source degrades to the unavailable marker, never an error" do
      goal!()
      Application.put_env(:mcp, :food_activity_source, fn _date -> raise "health exploded" end)

      s = Food.day_summary(@date)

      assert s["activity_adjustment_unavailable"] == true
      refute Map.has_key?(s, "activity_adjustment")
      # the food summary itself is intact
      assert s["goals"]["daily_kcal"] == 2000.0
    end

    test "the :disabled seam (the suite default) adds no adjustment keys at all" do
      goal!()

      s = Food.day_summary(@date)

      refute Map.has_key?(s, "activity_adjustment")
      refute Map.has_key?(s, "activity_adjustment_unavailable")
      refute Map.has_key?(s, "adjusted_goals")
    end

    test "get_context's food section carries the bonus on a workout day, nothing on rest days" do
      goal!()
      source(by_kind([{"strength", 60, 400}]))

      assert {:ok, %{"food" => food}} =
               call_tool(GetContext, %{}, frame(["mcp:read", "food:read"]))

      assert food["workout_bonus_kcal"] == 193
      assert food["adjusted_goal_kcal"] == 2193.0
      assert is_number(food["adjusted_remaining_kcal"])

      source(%{})

      assert {:ok, %{"food" => rest}} =
               call_tool(GetContext, %{}, frame(["mcp:read", "food:read"]))

      refute Map.has_key?(rest, "workout_bonus_kcal")
      refute Map.has_key?(rest, "adjusted_goal_kcal")
      refute Map.has_key?(rest, "adjusted_remaining_kcal")
    end
  end
end
