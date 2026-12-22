defmodule Mcp.FoodAnalyticsTest do
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Analytics, Goals, Dates, Entry}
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
          local_date: "2026-06-01",
          input_modality: "text",
          status: "analyzed"
        },
        attrs
      )
    )
  end

  # ── pure goal math ──────────────────────────────────────────────────────────

  test "Goals.compute_target_goals matches Mifflin-St Jeor by hand" do
    p =
      Goals.compute_target_goals(%{
        weight_kg: 80,
        height_cm: 180,
        age_years: 30,
        sex: "male",
        activity_level: "sedentary",
        weekly_loss_kg: 0.5
      })

    # bmr 1780, tdee 2136, deficit 550 -> 1586 kcal
    assert p["bmr"] == 1780
    assert p["tdee"] == 2136
    assert p["daily_kcal"] == 1586
    assert p["daily_protein_g"] == 160
    assert p["daily_fat_g"] == 44
    assert p["daily_carbs_g"] == 138
    assert p["weekly_loss_kg"] == 0.5
  end

  # ── query_history ───────────────────────────────────────────────────────────

  test "query_history fills the range and sums per day, and rolls week buckets" do
    entry!(%{local_date: "2026-06-01", total_kcal: 100.0})
    entry!(%{local_date: "2026-06-02", total_kcal: 200.0})
    entry!(%{local_date: "2026-06-03", total_kcal: 300.0})

    res = Analytics.query_history("kcal", "sum", %{start: "2026-06-01", end: "2026-06-04"}, "day")
    assert length(res["series"]) == 4
    assert Enum.map(res["series"], & &1["value"]) == [100.0, 200.0, 300.0, 0.0]
    assert res["summary"]["sum"] == 600.0
    assert res["summary"]["max"] == 300.0

    wk = Analytics.query_history("kcal", "sum", %{start: "2026-06-01", end: "2026-06-03"}, "week")
    assert [%{"value" => 600.0}] = wk["series"]
  end

  # ── adherence ───────────────────────────────────────────────────────────────

  test "get_adherence_summary computes per-metric goal tracking + streak" do
    {:ok, _} =
      Food.set_goals(%{
        "daily_kcal" => 2000,
        "daily_protein_g" => 150,
        "daily_carbs_g" => 200,
        "daily_fat_g" => 60,
        "effective_from" => "2026-05-01"
      })

    entry!(%{local_date: "2026-06-01", total_kcal: 1800.0})
    entry!(%{local_date: "2026-06-02", total_kcal: 2200.0})

    res = Analytics.get_adherence_summary(%{start: "2026-06-01", end: "2026-06-03"}, ["kcal"])
    assert res["days_in_window"] == 3
    assert res["days_logged"] == 2
    assert res["coverage_pct"] == 66.7
    # window ends on an unlogged day, so the streak is 0
    assert res["logging_streak"] == 0

    k = res["metrics"]["kcal"]
    assert k["avg_consumed"] == 2000.0
    assert k["daily_goal"] == 2000.0
    assert k["pct_of_goal"] == 100.0
    assert k["days_under_goal"] == 1
    assert k["days_over_goal"] == 1
    assert k["days_within_10pct"] == 2
    assert k["days_evaluated"] == 2
  end

  # ── caffeine pharmacokinetics ───────────────────────────────────────────────

  test "analyze_caffeine decays one half-life to half the dose" do
    t = 1_700_000_000_000
    e = entry!(%{eaten_at: t})

    Repo.query!(
      "INSERT INTO food_items (entry_id, position, food_label, identity_source, portion_source, nutrition_source, caffeine_mg) VALUES (?,?,?,?,?,?,?)",
      [e.id, 0, "Coffee", "llm", "llm", "llm", 100]
    )

    now = Analytics.analyze_caffeine(%{"at" => t})
    assert now["current_mg"] == 100.0
    assert length(now["doses"]) == 1

    later = Analytics.analyze_caffeine(%{"at" => t + 5 * 3_600_000})
    assert later["current_mg"] == 50.0
  end

  # ── export ──────────────────────────────────────────────────────────────────

  test "export_csv daily_totals emits a header + one row per day" do
    entry!(%{local_date: "2026-06-01", total_kcal: 100.0, meal_type: "lunch"})

    {:ok, res} = Analytics.export_csv("2026-06-01", "2026-06-03", "daily_totals")
    assert res["row_count"] == 1
    assert String.starts_with?(res["csv"], "local_date,kcal,")
    assert res["csv"] =~ "2026-06-01"

    {:ok, empty} = Analytics.export_csv("2020-01-01", "2020-01-02", "daily_totals")
    assert empty == %{"csv" => "", "row_count" => 0}
  end

  test "export_csv neutralizes formula-leading text and preserves ordinary CSV values" do
    dangerous = ["=SUM(1,2)", "+1+1", "-1+1", "@SUM(A1:A2)", "\t=1+1", "\r=1+1"]

    for {notes, index} <- Enum.with_index(dangerous) do
      entry!(%{
        eaten_at: index,
        notes: notes,
        total_kcal: if(index == 0, do: -42.5, else: nil)
      })
    end

    entry!(%{
      eaten_at: 100,
      notes: "ordinary, \"quoted\"\nÜber",
      total_kcal: 12.5
    })

    {:ok, entries} = Analytics.export_csv("2026-06-01", "2026-06-01", "entries")

    for value <- dangerous do
      assert entries["csv"] =~ csv_cell("'" <> value)
    end

    assert entries["csv"] =~ csv_cell("ordinary, \"quoted\"\nÜber")
    assert entries["csv"] =~ ",-42.5,"
    refute entries["csv"] =~ ",'-42.5,"

    entry = entry!(%{eaten_at: 200})

    Repo.query!(
      """
      INSERT INTO food_items (
        entry_id, position, food_label, identity_source, portion_source,
        nutrition_source, portion_desc, notes
      ) VALUES (?,?,?,?,?,?,?,?)
      """,
      [entry.id, 0, "=LABEL()", "llm", "llm", "llm", "+portion", "@note"]
    )

    {:ok, items} = Analytics.export_csv("2026-06-01", "2026-06-01", "items")

    for value <- ["=LABEL()", "+portion", "@note"] do
      assert items["csv"] =~ csv_cell("'" <> value)
    end
  end

  # ── goal proposals against the DB ───────────────────────────────────────────

  test "compute_target_goals reads the profile + latest weight" do
    {:ok, _} =
      Food.set_user_profile(%{
        "height_cm" => 180,
        "date_of_birth" => "1990-01-01",
        "sex" => "male",
        "activity_level" => "sedentary"
      })

    {:ok, _} = Food.log_weight(80)

    {:ok, %{"proposal" => p}} =
      Analytics.compute_target_goals(%{"weekly_loss_kg" => 0.5, "age_years" => 30})

    assert p["daily_kcal"] == 1586
  end

  test "compute_target_goals errors when the profile is incomplete" do
    assert {:error, msg} = Analytics.compute_target_goals(%{"weekly_loss_kg" => 0.5})
    assert msg =~ "user_profile incomplete"
  end

  test "recalibrate_goals_from_history needs >=2 weights, else proposes nothing" do
    assert {:ok, res} =
             Analytics.recalibrate_goals_from_history(%{"weekly_loss_kg" => 0.5, "sex" => "male"})

    assert res["proposal"] == nil
    assert [w | _] = res["warnings"]
    assert w =~ "at least 2 weight datapoints"
  end

  test "recalibrate_goals_from_history estimates TDEE from observed weight change" do
    today = Dates.today()
    d14 = Dates.minus_days(today, 14)

    Repo.query!(
      "INSERT INTO weight_log (logged_at, local_date, weight_kg, source) VALUES (?,?,?,?)",
      [0, d14, 80.0, "manual"]
    )

    Repo.query!(
      "INSERT INTO weight_log (logged_at, local_date, weight_kg, source) VALUES (?,?,?,?)",
      [1, today, 79.0, "manual"]
    )

    entry!(%{local_date: today, total_kcal: 2000.0})

    {:ok, res} =
      Analytics.recalibrate_goals_from_history(%{"weekly_loss_kg" => 0.5, "sex" => "male"})

    assert res["proposal"]["daily_kcal"] > 0
    assert res["observed"]["weight"]["delta_kg"] == -1.0
    assert is_integer(res["observed"]["estimated_tdee"])
  end

  defp csv_cell(value) do
    if String.match?(value, ~r/[",\r\n]/) do
      "\"" <> String.replace(value, "\"", "\"\"") <> "\""
    else
      value
    end
  end
end
