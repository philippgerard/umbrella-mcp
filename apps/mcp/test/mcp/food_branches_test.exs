defmodule Mcp.FoodBranchesTest do
  @moduledoc "Branch coverage for food.ex / food/edit.ex / food/analytics.ex — error paths, validation, edge cases, non-LLM branches."
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Analytics, Edit, Memory, Entry}
  alias Mcp.Repos.Food, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Food, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp entry!(attrs) do
    Repo.insert!(
      struct(
        %Entry{
          logged_at: 0,
          eaten_at: 0,
          local_date: "2026-06-01",
          input_modality: "text",
          status: "analyzed"
        },
        attrs
      )
    )
  end

  defp item!(entry_id, overrides \\ %{}) do
    base = %{
      "food_label" => "Oatmeal",
      "identity_source" => "llm",
      "identity_kind" => "generic",
      "portion_source" => "llm",
      "portion_g" => 200,
      "portion_desc" => "1 bowl",
      "nutrition_source" => "usda",
      "nutrition_source_ref" => "usda:1",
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

  # ── food.ex: day_summary ──────────────────────────────────────────────────

  test "day_summary counts open (non-analyzed) entries" do
    entry!(%{local_date: "2026-06-01", status: "analyzed", total_kcal: 100.0})
    entry!(%{local_date: "2026-06-01", status: "unanalyzed", total_kcal: 50.0})

    s = Food.day_summary("2026-06-01")
    assert s["entries"] == 2
    assert s["open_entries"] == 1
  end

  test "day_summary remaining drops nil goal fields" do
    # daily_water_ml omitted ⇒ nil ⇒ sub(nil, _) drops it from remaining
    {:ok, _} =
      Food.set_goals(%{
        "daily_kcal" => 2000,
        "daily_protein_g" => 150,
        "daily_carbs_g" => 200,
        "daily_fat_g" => 60,
        "effective_from" => "2026-01-01"
      })

    entry!(%{local_date: "2026-06-01", total_kcal: 800.0})

    s = Food.day_summary("2026-06-01")
    assert s["remaining"]["kcal"] == 1200.0
    refute Map.has_key?(s["remaining"], "water_ml")
  end

  # ── food.ex: log_barcode idempotency + respond shapes ─────────────────────

  test "log_barcode short-circuits on a duplicate crid and returns the full response" do
    e = entry!(%{client_request_id: "bc1", input_modality: "barcode"})
    item!(e.id)

    assert {:ok, res} = Food.log_barcode(%{"client_request_id" => "bc1"})
    assert res["entry"]["id"] == e.id
    assert [%{"food_label" => "Oatmeal"}] = res["items"]
    assert Map.has_key?(res, "daily_totals")
  end

  test "log_barcode minimal_response returns the compact envelope" do
    e = entry!(%{client_request_id: "bc2", input_modality: "barcode", status: "analyzed"})
    item!(e.id)

    assert {:ok, res} =
             Food.log_barcode(%{"client_request_id" => "bc2", "minimal_response" => true})

    assert res["entry_id"] == e.id
    assert res["item_count"] == 1
    assert res["status"] == "analyzed"
    assert Map.has_key?(res, "daily_totals")
    refute Map.has_key?(res, "entry")
  end

  test "log_barcode rejects an invalid portion before reserving an entry" do
    assert {:error, message} =
             Food.log_barcode(%{"barcode" => "5012345", "grams_consumed" => -1})

    assert message ==
             "Invalid barcode portion; grams_consumed must be within supported bounds"

    assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM food_entries", [])
  end

  # ── food.ex: image resolution error branches (no network) ─────────────────

  test "lookup_food rejects image_base64 that is not valid base64" do
    assert {:error, msg} =
             Food.lookup_food(%{"image_base64" => "@@@", "image_mime" => "image/jpeg"})

    assert msg =~ "not valid base64"
  end

  test "lookup_food rejects image_base64 without image_mime" do
    assert {:error, msg} = Food.lookup_food(%{"image_base64" => "Zm9v"})
    assert msg =~ "image_mime is required"
  end

  # ── food.ex: writes ───────────────────────────────────────────────────────

  test "log_weight stores body_fat_pct + notes" do
    assert {:ok, _} =
             Food.log_weight(80.0, %{
               logged_at: 1_780_000_000_000,
               body_fat_pct: 18,
               notes: "morning"
             })

    [w] = Food.weight_history(%{})
    assert w["body_fat_pct"] == 18.0
    assert w["notes"] == "morning"
    assert w["source"] == "manual"
  end

  test "set_goals parses numeric strings and ignores unparseable ones" do
    {:ok, _} =
      Food.set_goals(%{
        "daily_kcal" => "2000.5",
        "daily_protein_g" => 150,
        "daily_carbs_g" => 200,
        "daily_fat_g" => 60,
        "daily_sugar_g" => "nope",
        "effective_from" => "2026-01-01"
      })

    g = Food.active_goal("2026-06-01")
    assert g.daily_kcal == 2000.5
    assert g.daily_sugar_g == nil
  end

  # ── food.ex: list_entries / weight_history windows ────────────────────────

  test "list_entries filters by start+end range, start-only, and clamps the limit" do
    a = entry!(%{local_date: "2026-06-01", eaten_at: 1})
    b = entry!(%{local_date: "2026-06-02", eaten_at: 2})
    c = entry!(%{local_date: "2026-06-05", eaten_at: 3})

    ranged = Food.list_entries(%{start: "2026-06-01", end: "2026-06-02"})
    assert Enum.map(ranged, & &1["id"]) == [b.id, a.id]

    from_start = Food.list_entries(%{start: "2026-06-02"})
    assert Enum.map(from_start, & &1["id"]) == [c.id, b.id]

    clamped = Food.list_entries(%{date: "2026-06-01", limit: 0})
    assert length(clamped) == 1
  end

  test "weight_history honours the from/to window" do
    for {d, w} <- [{"2026-06-18", 81.0}, {"2026-06-20", 80.0}, {"2026-06-25", 79.0}] do
      Repo.query!(
        "INSERT INTO weight_log (logged_at, local_date, weight_kg, source) VALUES (?,?,?,?)",
        [0, d, w, "manual"]
      )
    end

    dates =
      Food.weight_history(%{from: "2026-06-19", to: "2026-06-21"})
      |> Enum.map(& &1["local_date"])

    assert dates == ["2026-06-20"]
  end

  # ── food/edit.ex: update_entry ────────────────────────────────────────────

  test "update_entry without an id errors" do
    assert {:error, msg} = Edit.update_entry(%{"meal_type" => "lunch"})
    assert msg =~ "id is required"
  end

  test "update_entry sets notes + status" do
    e = entry!(%{})

    {:ok, res} =
      Edit.update_entry(%{"id" => e.id, "notes" => "later", "status" => "needs_review"})

    assert res["notes"] == "later"
    assert res["status"] == "needs_review"
  end

  # ── food/edit.ex: update_item branches ────────────────────────────────────

  test "update_item with no item fields errors" do
    e = entry!(%{})
    id = item!(e.id)
    assert {:error, msg} = Edit.update_item(%{"id" => id})
    assert msg =~ "No fields to update"
  end

  test "update_item of a non-nutrient field leaves the source + macros untouched" do
    e = entry!(%{})
    id = item!(e.id)

    {:ok, %{"item" => row}} = Edit.update_item(%{"id" => id, "notes" => "tasty"})
    assert row["notes"] == "tasty"
    assert row["nutrition_source"] == "usda"
    assert row["kcal"] == 136.0
  end

  test "update_item portion edit rescales a whole-confirmed nutrient vector" do
    e = entry!(%{})
    id = item!(e.id)
    {:ok, _} = Edit.confirm_item(id)

    {:ok, %{"item" => row}} = Edit.update_item(%{"id" => id, "portion_g" => 100})
    assert row["portion_g"] == 100
    assert row["kcal"] == 68.0
  end

  test "update_item portion edit rescales a liquid's water_ml" do
    e = entry!(%{})

    id =
      item!(e.id, %{
        "food_label" => "Juice",
        "identity_kind" => "liquid",
        "portion_g" => 250,
        "nutrients_per_100g" => %{"kcal_per_100g" => 45, "water_per_100g" => 100}
      })

    assert one("SELECT water_ml FROM food_items WHERE id = ?", [id]) == 250.0

    {:ok, %{"item" => row}} = Edit.update_item(%{"id" => id, "portion_g" => 500})
    assert row["water_ml"] == 500.0
    assert row["kcal"] == 225.0
  end

  test "update_item merges manual_overrides across successive nutrient edits" do
    e = entry!(%{})
    id = item!(e.id)

    {:ok, _} = Edit.update_item(%{"id" => id, "kcal" => 999})
    {:ok, %{"item" => row}} = Edit.update_item(%{"id" => id, "protein_g" => 50})

    assert Enum.sort(Jason.decode!(row["manual_overrides"])) == ["kcal", "protein_g"]
    assert row["nutrition_source"] == "manual"
  end

  # ── food/edit.ex: confirm_item ────────────────────────────────────────────

  test "confirm_item without a positive portion remembers stored per-100g columns" do
    e = entry!(%{})
    id = item!(e.id, %{"portion_g" => nil})

    {:ok, %{"item" => row}} = Edit.confirm_item(id)
    assert row["nutrition_source"] == "manual"
    mem = Memory.get("Oatmeal")
    assert mem["kcal_per_100g"] == 68
  end

  # ── analytics: query_history ──────────────────────────────────────────────

  test "query_history groups by month and applies avg/min/max aggregates" do
    entry!(%{local_date: "2026-06-01", total_kcal: 100.0})
    entry!(%{local_date: "2026-06-02", total_kcal: 300.0})

    win = %{start: "2026-06-01", end: "2026-06-02"}

    m = Analytics.query_history("kcal", "sum", win, "month")
    assert [%{"bucket" => "2026-06", "value" => 400.0}] = m["series"]

    mx = Analytics.query_history("kcal", "max", win, "week")
    assert [%{"value" => 300.0}] = mx["series"]

    mn = Analytics.query_history("kcal", "min", win, "week")
    assert [%{"value" => 100.0}] = mn["series"]

    av = Analytics.query_history("kcal", "avg", win, "week")
    assert [%{"value" => 200.0}] = av["series"]
  end

  test "query_history kcal_vs_goal subtracts the goal, or 0 when none is set" do
    entry!(%{local_date: "2026-06-01", total_kcal: 1800.0})
    win = %{start: "2026-06-01", end: "2026-06-01"}

    none = Analytics.query_history("kcal_vs_goal", "sum", win, "day")
    assert [%{"value" => v}] = none["series"]
    assert v == 0.0

    {:ok, _} =
      Food.set_goals(%{
        "daily_kcal" => 2000,
        "daily_protein_g" => 150,
        "daily_carbs_g" => 200,
        "daily_fat_g" => 60,
        "effective_from" => "2026-01-01"
      })

    with_goal = Analytics.query_history("kcal_vs_goal", "sum", win, "day")
    assert [%{"value" => -200.0}] = with_goal["series"]
  end

  test "query_history over a reversed window yields an empty, zeroed summary" do
    res = Analytics.query_history("kcal", "sum", %{start: "2026-06-05", end: "2026-06-01"}, "day")
    assert res["series"] == []
    assert res["summary"]["n"] == 0
    assert res["summary"]["avg"] == 0
    assert res["summary"]["min"] == 0
    assert res["summary"]["max"] == 0
  end

  # ── analytics: adherence ──────────────────────────────────────────────────

  test "get_adherence_summary defaults its metrics and reports a non-zero streak" do
    entry!(%{local_date: "2026-06-01", total_kcal: 1800.0, total_protein_g: 100.0})
    entry!(%{local_date: "2026-06-02", total_kcal: 2000.0, total_protein_g: 110.0})

    res = Analytics.get_adherence_summary(%{start: "2026-06-01", end: "2026-06-02"})
    # default metric set includes protein_g
    assert Map.has_key?(res["metrics"], "protein_g")
    assert res["days_logged"] == 2
    assert res["logging_streak"] == 2
  end

  test "get_adherence_summary leaves goal fields nil when no goal is set" do
    entry!(%{local_date: "2026-06-01", total_kcal: 1800.0})

    res = Analytics.get_adherence_summary(%{start: "2026-06-01", end: "2026-06-01"}, ["kcal"])
    k = res["metrics"]["kcal"]
    assert k["daily_goal"] == nil
    assert k["pct_of_goal"] == nil
    assert k["avg_consumed"] == 1800.0
  end

  test "get_adherence_summary over a reversed window has zero coverage" do
    res = Analytics.get_adherence_summary(%{start: "2026-06-05", end: "2026-06-01"})
    assert res["days_in_window"] == 0
    assert res["coverage_pct"] == 0
  end

  # ── analytics: goal proposals ─────────────────────────────────────────────

  test "compute_target_goals errors when the profile is complete but no weight exists" do
    {:ok, _} =
      Food.set_user_profile(%{
        "height_cm" => 180,
        "date_of_birth" => "1990-01-01",
        "sex" => "male",
        "activity_level" => "sedentary"
      })

    assert {:error, msg} = Analytics.compute_target_goals(%{})
    assert msg =~ "weight_kg required"
  end

  test "recalibrate_goals_from_history errors without a sex" do
    assert {:error, msg} = Analytics.recalibrate_goals_from_history(%{})
    assert msg =~ "sex required"
  end

  test "recalibrate_goals_from_history reads sex from the profile and warns on a short span" do
    {:ok, _} = Food.set_user_profile(%{"sex" => "female"})

    today = Mcp.Food.Dates.today()
    d10 = Mcp.Food.Dates.minus_days(today, 10)

    for {ts, d, w} <- [{0, d10, 80.0}, {1, today, 79.0}] do
      Repo.query!(
        "INSERT INTO weight_log (logged_at, local_date, weight_kg, source) VALUES (?,?,?,?)",
        [ts, d, w, "manual"]
      )
    end

    entry!(%{local_date: today, total_kcal: 2000.0})

    {:ok, res} = Analytics.recalibrate_goals_from_history(%{"weekly_loss_kg" => 0.5})
    assert res["proposal"]["daily_kcal"] > 0
    assert Enum.any?(res["warnings"], &(&1 =~ "span is only"))
  end

  test "recalibrate_goals_from_history warns when the weight signal is small" do
    today = Mcp.Food.Dates.today()
    d20 = Mcp.Food.Dates.minus_days(today, 20)

    for {ts, d, w} <- [{0, d20, 80.0}, {1, today, 80.1}] do
      Repo.query!(
        "INSERT INTO weight_log (logged_at, local_date, weight_kg, source) VALUES (?,?,?,?)",
        [ts, d, w, "manual"]
      )
    end

    {:ok, res} =
      Analytics.recalibrate_goals_from_history(%{"sex" => "male", "weekly_loss_kg" => 0.5})

    assert Enum.any?(res["warnings"], &(&1 =~ "signal is small"))
  end

  # ── analytics: caffeine pharmacokinetics ──────────────────────────────────

  test "analyze_caffeine with no doses reports nothing in the system" do
    res = Analytics.analyze_caffeine(%{"at" => 1_700_000_000_000})
    assert res["current_mg"] == 0.0
    assert res["doses"] == []
    assert res["hours_until_threshold"] == 0
    refute Map.has_key?(res, "peak_mg")
  end

  test "analyze_caffeine computes clearance, bedtime, and a forward series" do
    t = 1_700_000_000_000
    e = entry!(%{eaten_at: t})

    Repo.query!(
      "INSERT INTO food_items (entry_id, position, food_label, identity_source, portion_source, nutrition_source, caffeine_mg) VALUES (?,?,?,?,?,?,?)",
      [e.id, 0, "Coffee", "llm", "llm", "llm", 200]
    )

    res =
      Analytics.analyze_caffeine(%{
        "at" => t,
        "threshold_mg" => 100,
        "bedtime" => "23:00",
        "through" => t + 3_600_000
      })

    assert res["current_mg"] == 200.0
    assert res["hours_until_threshold"] > 5.0
    assert Map.has_key?(res, "clears_threshold_at")
    assert is_number(res["bedtime_mg"])
    assert Map.has_key?(res, "bedtime_at")
    assert length(res["series"]) == 3
    assert res["peak_mg"] == 200.0
  end

  test "analyze_caffeine accepts an ISO bedtime" do
    t = 1_700_000_000_000
    e = entry!(%{eaten_at: t})

    Repo.query!(
      "INSERT INTO food_items (entry_id, position, food_label, identity_source, portion_source, nutrition_source, caffeine_mg) VALUES (?,?,?,?,?,?,?)",
      [e.id, 0, "Coffee", "llm", "llm", "llm", 100]
    )

    res = Analytics.analyze_caffeine(%{"at" => t, "bedtime" => "2026-06-26T23:00:00Z"})
    assert is_number(res["bedtime_mg"])
  end

  # ── analytics: export_csv ─────────────────────────────────────────────────

  test "export_csv emits entries with quoted fields and items granularity" do
    e = entry!(%{local_date: "2026-06-01", total_kcal: 100.0, meal_type: "lunch", notes: "a,b"})
    item!(e.id)

    {:ok, ent} = Analytics.export_csv("2026-06-01", "2026-06-01", "entries")
    assert ent["row_count"] == 1
    assert String.contains?(ent["csv"], "\"a,b\"")

    {:ok, items} = Analytics.export_csv("2026-06-01", "2026-06-01", "items")
    assert items["row_count"] == 1
    assert String.starts_with?(items["csv"], "id,entry_id,")
  end
end
