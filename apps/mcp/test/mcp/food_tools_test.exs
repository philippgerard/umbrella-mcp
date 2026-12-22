defmodule Mcp.FoodToolsTest do
  @moduledoc "Tool-wrapper (execute/2) coverage for the food tools — arg coercion, branching, error envelopes, response shape, and that writes hit the DB."
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers

  alias Mcp.Food
  alias Mcp.Repos.Food, as: Repo
  alias Mcp.Food.{Entry, Goal, Weight}

  @date "2026-06-23"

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
          local_date: @date,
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

    %{rows: [[id | _] | _]} =
      Repo.query!("SELECT id FROM food_items WHERE entry_id = ? ORDER BY id DESC LIMIT 1", [
        entry_id
      ])

    id
  end

  # ── read tools ──────────────────────────────────────────────────────────────

  test "get_day_summary sums the day's entries" do
    entry!(%{total_kcal: 400.0, total_protein_g: 20.0})
    entry!(%{total_kcal: 600.0})

    assert {:ok, s} = call_tool(Mcp.Tools.FoodGetDaySummary, %{date: @date})
    assert s["date"] == @date
    assert s["entries"] == 2
    assert s["totals"]["kcal"] == 1000.0
  end

  test "get_day_summary defaults to today when no date given" do
    assert {:ok, s} = call_tool(Mcp.Tools.FoodGetDaySummary, %{})
    assert s["date"] == Food.today_local_date()
  end

  test "get_entries lists a day's entries and applies the status filter" do
    a = entry!(%{meal_type: "lunch"})
    entry!(%{status: "needs_review", meal_type: "dinner"})

    assert {:ok, %{"entries" => all}} = call_tool(Mcp.Tools.FoodGetEntries, %{date: @date})
    assert length(all) == 2

    assert {:ok, %{"entries" => [one]}} =
             call_tool(Mcp.Tools.FoodGetEntries, %{date: @date, status: "analyzed"})

    assert one["id"] == a.id
  end

  test "get_entry returns the entry with items; unknown id errors" do
    e = entry!(%{notes: "pasta night"})
    item!(e.id)

    assert {:ok, full} = call_tool(Mcp.Tools.FoodGetEntry, %{id: e.id})
    assert full["notes"] == "pasta night"
    assert [%{"food_label" => "Oatmeal"}] = full["items"]

    assert {:error, msg} = call_tool(Mcp.Tools.FoodGetEntry, %{id: 999_999})
    assert msg =~ "no entry"
  end

  test "get_goals reports none set, then echoes the active goal" do
    assert {:ok, %{"goals" => nil, "message" => _}} = call_tool(Mcp.Tools.FoodGetGoals, %{})

    Repo.insert!(%Goal{
      effective_from: "2026-01-01",
      daily_kcal: 2000.0,
      daily_protein_g: 150.0,
      daily_carbs_g: 200.0,
      daily_fat_g: 60.0,
      created_at: 0
    })

    assert {:ok, g} = call_tool(Mcp.Tools.FoodGetGoals, %{})
    assert g["daily_kcal"] == 2000.0
  end

  test "get_weight_history returns measurements" do
    Repo.insert!(%Weight{
      logged_at: 1,
      local_date: "2026-06-20",
      weight_kg: 80.0,
      source: "manual"
    })

    assert {:ok, %{"measurements" => [w]}} =
             call_tool(Mcp.Tools.FoodGetWeightHistory, %{limit: 10})

    assert w["weight_kg"] == 80.0
  end

  test "get_user_profile reports no profile, then echoes after set" do
    assert {:ok, %{"profile" => nil}} = call_tool(Mcp.Tools.FoodGetUserProfile, %{})
    {:ok, _} = Food.set_user_profile(%{"height_cm" => 180, "sex" => "male"})

    assert {:ok, p} = call_tool(Mcp.Tools.FoodGetUserProfile, %{})
    assert p["height_cm"] == 180.0
  end

  test "get_needs_review lists only flagged entries" do
    entry!(%{status: "analyzed", eaten_at: 1})
    nr = entry!(%{status: "needs_review", eaten_at: 2})

    assert {:ok, %{"entries" => entries}} = call_tool(Mcp.Tools.FoodGetNeedsReview, %{})
    assert Enum.map(entries, & &1["id"]) == [nr.id]
  end

  # ── write tools ─────────────────────────────────────────────────────────────

  test "log_weight logs a measurement; a second same-day call errors" do
    assert {:ok, res} = call_tool(Mcp.Tools.FoodLogWeight, %{weight_kg: 80})
    assert is_integer(res["id"]) and is_binary(res["local_date"])
    assert [%{"weight_kg" => 80.0}] = Food.weight_history(%{})

    assert {:error, msg} = call_tool(Mcp.Tools.FoodLogWeight, %{weight_kg: 79})
    assert msg =~ "Already logged"
  end

  test "log_water logs water and is idempotent on client_request_id" do
    assert {:ok, res} = call_tool(Mcp.Tools.FoodLogWater, %{ml: 500})
    assert res["daily_totals"]["totals"]["water_ml"] == 500.0
    assert {:ok, full} = Food.get_entry(res["entry_id"])
    assert [%{"food_label" => "Water"}] = full["items"]

    {:ok, _} = call_tool(Mcp.Tools.FoodLogWater, %{ml: 300, client_request_id: "w1"})
    {:ok, _} = call_tool(Mcp.Tools.FoodLogWater, %{ml: 300, client_request_id: "w1"})
    assert length(Food.list_entries(%{date: Food.today_local_date(), limit: 200})) == 2
  end

  test "set_goals versions a goal and makes it active" do
    assert {:ok, res} =
             call_tool(Mcp.Tools.FoodSetGoals, %{
               daily_kcal: 2000,
               daily_protein_g: 150,
               daily_carbs_g: 200,
               daily_fat_g: 60
             })

    assert is_integer(res["id"])
    assert Food.goals()["daily_kcal"] == 2000.0
  end

  test "set_user_profile upserts and echoes the merged profile" do
    assert {:ok, p} = call_tool(Mcp.Tools.FoodSetUserProfile, %{height_cm: 180, sex: "male"})
    assert p["height_cm"] == 180.0 and p["sex"] == "male"
    assert Food.user_profile()["height_cm"] == 180.0
  end

  test "update_entry edits a field; no-field and unknown id error" do
    e = entry!(%{})

    assert {:ok, res} = call_tool(Mcp.Tools.FoodUpdateEntry, %{id: e.id, meal_type: "lunch"})
    assert res["meal_type"] == "lunch"
    assert {:ok, reread} = Food.get_entry(e.id)
    assert reread["meal_type"] == "lunch"

    assert {:error, m1} = call_tool(Mcp.Tools.FoodUpdateEntry, %{id: e.id})
    assert m1 =~ "No fields"

    assert {:error, m2} = call_tool(Mcp.Tools.FoodUpdateEntry, %{id: 999_999, meal_type: "lunch"})
    assert m2 =~ "no entry"
  end

  test "delete_entry removes the entry and its items" do
    e = entry!(%{})
    item!(e.id)

    assert {:ok, %{"deleted" => 1}} = call_tool(Mcp.Tools.FoodDeleteEntry, %{id: e.id})
    assert {:error, _} = Food.get_entry(e.id)
  end

  test "update_item rescales macros from a portion edit; unknown id errors" do
    e = entry!(%{})
    id = item!(e.id)

    assert {:ok, %{"item" => row}} =
             call_tool(Mcp.Tools.FoodUpdateItem, %{id: id, portion_g: 100})

    assert row["kcal"] == 68.0

    assert {:error, msg} = call_tool(Mcp.Tools.FoodUpdateItem, %{id: 999_999, portion_g: 100})
    assert msg =~ "Item not found"
  end

  test "update_item publishes and enforces bounded numeric input while accepting zero" do
    schema = Mcp.Tools.FoodUpdateItem.input_schema()
    properties = schema["properties"]

    assert properties["portion_g"]["oneOf"] == [
             %{"type" => "number", "minimum" => 0.001, "maximum" => 100_000},
             %{"type" => "integer", "minimum" => 1, "maximum" => 100_000}
           ]

    assert properties["kcal"]["oneOf"] == [
             %{"type" => "number", "minimum" => 0, "maximum" => 950_000},
             %{"type" => "integer", "minimum" => 0, "maximum" => 950_000}
           ]

    assert properties["alcohol_g"]["oneOf"] == [
             %{"type" => "number", "minimum" => 0, "maximum" => 105_000},
             %{"type" => "integer", "minimum" => 0, "maximum" => 105_000}
           ]

    raw_schema =
      Mcp.Tools.FoodUpdateItem.__mcp_raw_schema__()
      |> Anubis.Server.Component.__clean_schema_for_peri__()

    assert {:ok, %{alcohol_g: 0}} = Peri.validate(raw_schema, %{id: 1, alcohol_g: 0})
    assert {:error, _} = Peri.validate(raw_schema, %{id: 1, portion_g: 0})
    assert {:error, _} = Peri.validate(raw_schema, %{id: 1, kcal: -1})
    assert {:error, _} = Peri.validate(raw_schema, %{id: 1, caffeine_mg: 100_000_001})

    barcode_schema = Mcp.Tools.FoodLogBarcode.input_schema()["properties"]["grams_consumed"]
    assert barcode_schema["oneOf"] == properties["portion_g"]["oneOf"]
  end

  test "log_barcode returns a bounded domain error before creating an entry" do
    before_count = Repo.query!("SELECT COUNT(*) FROM food_entries", []).rows

    assert {:error, message} =
             call_tool(Mcp.Tools.FoodLogBarcode, %{
               barcode: "5012345",
               grams_consumed: 100_001
             })

    assert message =~ "Invalid barcode portion"
    assert Repo.query!("SELECT COUNT(*) FROM food_entries", []).rows == before_count
  end

  test "public update_item rejects invalid numeric values without changing persisted state" do
    entry = entry!(%{status: "needs_review", status_reason: "pending"})
    item = item!(entry.id, %{"nutrition_confidence" => "low"})

    before = Food.get_entry(entry.id) |> elem(1)

    assert {:error, message} = call_tool(Mcp.Tools.FoodUpdateItem, %{id: item, kcal: -100})
    assert message =~ "Invalid item quantity"

    assert {:ok, after_entry} = Food.get_entry(entry.id)
    assert after_entry == before

    assert Repo.query!("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [item]).rows == [
             [0]
           ]

    assert Repo.query!("SELECT COUNT(*) FROM food_memory", []).rows == [[0]]
  end

  test "delete_item deletes a line item; unknown id errors" do
    e = entry!(%{})
    a = item!(e.id)
    item!(e.id, %{"food_label" => "Banana"})

    assert {:ok, %{"deleted" => 1, "entry_deleted" => false}} =
             call_tool(Mcp.Tools.FoodDeleteItem, %{id: a})

    assert {:error, msg} = call_tool(Mcp.Tools.FoodDeleteItem, %{id: 999_999})
    assert msg =~ "Item not found"
  end

  test "confirm_item pins the item manual; unknown id errors" do
    e = entry!(%{})
    id = item!(e.id, %{"nutrition_source" => "llm", "nutrition_source_ref" => nil})

    assert {:ok, %{"item" => row}} = call_tool(Mcp.Tools.FoodConfirmItem, %{id: id})
    assert row["nutrition_source"] == "manual"

    assert {:error, msg} = call_tool(Mcp.Tools.FoodConfirmItem, %{id: 999_999})
    assert msg =~ "Item not found"
  end

  # ── analytics tools ─────────────────────────────────────────────────────────

  test "query_history sums per day across an explicit range" do
    entry!(%{local_date: "2026-06-01", total_kcal: 100.0})
    entry!(%{local_date: "2026-06-02", total_kcal: 200.0})

    assert {:ok, res} =
             call_tool(Mcp.Tools.FoodQueryHistory, %{
               metric: "kcal",
               agg: "sum",
               start: "2026-06-01",
               end: "2026-06-02"
             })

    assert Enum.map(res["series"], & &1["value"]) == [100.0, 200.0]
    assert res["summary"]["sum"] == 300.0
  end

  test "get_adherence_summary tracks the goal over a window" do
    {:ok, _} =
      Food.set_goals(%{
        "daily_kcal" => 2000,
        "daily_protein_g" => 150,
        "daily_carbs_g" => 200,
        "daily_fat_g" => 60,
        "effective_from" => "2026-05-01"
      })

    entry!(%{local_date: "2026-06-01", total_kcal: 1800.0})

    assert {:ok, res} =
             call_tool(Mcp.Tools.FoodGetAdherenceSummary, %{
               start: "2026-06-01",
               end: "2026-06-01",
               metrics: ["kcal"]
             })

    assert res["metrics"]["kcal"]["daily_goal"] == 2000.0
  end

  test "compute_target_goals proposes from explicit args; errors when incomplete" do
    assert {:ok, res} =
             call_tool(Mcp.Tools.FoodComputeTargetGoals, %{
               weight_kg: 80,
               height_cm: 180,
               age_years: 30,
               sex: "male",
               activity_level: "sedentary",
               weekly_loss_kg: 0.5
             })

    assert res["proposal"]["daily_kcal"] == 1586

    assert {:error, msg} = call_tool(Mcp.Tools.FoodComputeTargetGoals, %{weekly_loss_kg: 0.5})
    assert msg =~ "incomplete"
  end

  test "recalibrate_goals_from_history returns a proposal envelope" do
    assert {:ok, res} =
             call_tool(Mcp.Tools.FoodRecalibrateGoals, %{weekly_loss_kg: 0.5, sex: "male"})

    assert res["proposal"] == nil
    assert [_ | _] = res["warnings"]
  end

  test "analyze_caffeine reports caffeine still in system from a logged dose" do
    t = 1_700_000_000_000
    e = entry!(%{eaten_at: t})

    Repo.query!(
      "INSERT INTO food_items (entry_id, position, food_label, identity_source, portion_source, nutrition_source, caffeine_mg) VALUES (?,?,?,?,?,?,?)",
      [e.id, 0, "Coffee", "llm", "llm", "llm", 100]
    )

    assert {:ok, res} = call_tool(Mcp.Tools.FoodAnalyzeCaffeine, %{at: t})
    assert res["current_mg"] == 100.0
  end

  test "export_csv emits CSV; an unknown granularity errors" do
    entry!(%{local_date: "2026-06-01", total_kcal: 100.0})

    assert {:ok, res} =
             call_tool(Mcp.Tools.FoodExportCsv, %{
               start_date: "2026-06-01",
               end_date: "2026-06-01",
               granularity: "daily_totals"
             })

    assert res["row_count"] == 1

    assert {:error, msg} =
             call_tool(Mcp.Tools.FoodExportCsv, %{
               start_date: "2026-06-01",
               end_date: "2026-06-01",
               granularity: "bogus"
             })

    assert msg =~ "unknown granularity"
  end

  # ── pipeline tools (fail closed without LLM/photo config — no network) ───────

  test "log_food fails closed without a description or image" do
    assert {:error, msg} = call_tool(Mcp.Tools.FoodLogFood, %{})
    assert msg =~ "required"
  end

  test "log_food rejects image_base64 without image_mime" do
    assert {:error, msg} = call_tool(Mcp.Tools.FoodLogFood, %{image_base64: "Zm9v"})
    assert msg =~ "image_mime is required"
  end

  test "lookup_food rejects image_base64 without image_mime" do
    assert {:error, msg} = call_tool(Mcp.Tools.FoodLookupFood, %{image_base64: "Zm9v"})
    assert msg =~ "image_mime is required"
  end

  test "reanalyze_entry refuses a non-reanalyzable entry and an unknown id" do
    s = entry!(%{input_modality: "structured", status: "analyzed"})
    assert {:error, m1} = call_tool(Mcp.Tools.FoodReanalyzeEntry, %{id: s.id})
    assert m1 =~ "Cannot reanalyze"

    assert {:error, m2} = call_tool(Mcp.Tools.FoodReanalyzeEntry, %{id: 999_999})
    assert m2 =~ "Entry not found"
  end
end
