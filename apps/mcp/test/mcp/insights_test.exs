defmodule Mcp.InsightsTest do
  @moduledoc """
  Insights (derived cross-context correlation): the per-day factor join,
  lag-shifted pairing, Pearson on known series, regimen on/off group means,
  and the parameter/insufficient-data guards.
  """
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers
  alias Mcp.Tools

  setup do
    health = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Health, shared: true)
    food = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Food, shared: true)

    # Hermeticity: a shell OPENROUTER_API_KEY must not switch the regimen name
    # normalizer on for the add_regimen_item seeds below.
    prev_key = Application.get_env(:mcp, :openrouter_api_key)
    Application.delete_env(:mcp, :openrouter_api_key)

    on_exit(fn ->
      if prev_key, do: Application.put_env(:mcp, :openrouter_api_key, prev_key)
      Ecto.Adapters.SQL.Sandbox.stop_owner(food)
      Ecto.Adapters.SQL.Sandbox.stop_owner(health)
    end)

    :ok
  end

  # ── seed helpers (public context writes where they exist) ────────────────────

  defp seed_food(date, kcal, caffeine) do
    Mcp.Repos.Food.insert!(%Mcp.Food.Entry{
      logged_at: 0,
      eaten_at: 0,
      local_date: date,
      input_modality: "text",
      status: "analyzed",
      total_kcal: kcal,
      total_caffeine_mg: caffeine
    })
  end

  defp seed_bio(date, attrs) do
    Mcp.Health.upsert_biometric_daily(
      Map.merge(%{"source" => "whoop", "local_date" => date}, attrs),
      provider_compatibility: true
    )
  end

  defp seed_activity(date, kcal, n) do
    Mcp.Health.upsert_activity(%{
      "source" => "test",
      "source_event_id" => "act-#{date}-#{n}",
      "started_at" => "#{date}T07:00:00Z",
      "ended_at" => "#{date}T08:00:00Z",
      "local_date" => date,
      "activity_kind" => "cardio_steady",
      "active_kcal" => kcal
    })
  end

  defp seed_weight(date, kg) do
    Mcp.Health.upsert_body_composition(
      %{
        "source" => "withings",
        "source_event_id" => "w-#{date}",
        "measured_at" => "#{date}T06:30:00Z",
        "local_date" => date,
        "weight_kg" => kg
      },
      provider_compatibility: true
    )
  end

  # ── daily_factors ────────────────────────────────────────────────────────────

  test "daily_factors joins all available factors per day and stays null-tolerant" do
    seed_food("2026-06-01", 1800.0, 200.0)
    seed_activity("2026-06-01", 300, 0)
    seed_activity("2026-06-01", 200, 1)
    seed_weight("2026-06-01", 82.5)
    seed_bio("2026-06-01", %{"sleep_minutes" => 400, "hrv_rmssd_ms" => 55})

    # a day with ONLY an outcome keeps it; missing factors are simply absent
    seed_bio("2026-06-02", %{"sleep_minutes" => 380})

    assert {:ok, %{"days" => [d1, d2, d3]}} =
             call_tool(Tools.InsightsDailyFactors, %{from: "2026-06-01", to: "2026-06-03"})

    assert d1["date"] == "2026-06-01"
    assert d1["kcal"] == 1800.0
    assert d1["caffeine_mg"] == 200.0
    assert d1["active_kcal"] == 500.0
    assert d1["weight_kg"] == 82.5
    assert d1["sleep_minutes"] == 400.0
    assert d1["hrv_rmssd_ms"] == 55.0

    assert d2["date"] == "2026-06-02"
    assert d2["sleep_minutes"] == 380.0
    refute Map.has_key?(d2, "kcal")
    refute Map.has_key?(d2, "caffeine_mg")
    refute Map.has_key?(d2, "active_kcal")
    refute Map.has_key?(d2, "weight_kg")

    # an unlogged day is present but empty — not zero-filled
    assert d3 == %{"date" => "2026-06-03"}
  end

  test "daily_factors validates the window" do
    assert {:error, msg} =
             call_tool(Tools.InsightsDailyFactors, %{from: "2026-06-02", to: "2026-06-01"})

    assert msg =~ "from must be <= to"

    assert {:error, msg} =
             call_tool(Tools.InsightsDailyFactors, %{from: "2020-01-01", to: "2026-06-01"})

    assert msg =~ "max 366 days"

    assert {:error, msg} =
             call_tool(Tools.InsightsDailyFactors, %{from: "junk", to: "2026-06-01"})

    assert msg =~ "Invalid date"
  end

  # ── correlate: lag ───────────────────────────────────────────────────────────

  test "lag_days pairs factor(d) with outcome(d + lag)" do
    # caffeine on day d, the following night logged under d+1
    seed_food("2026-06-01", 1000.0, 100.0)
    seed_food("2026-06-02", 1000.0, 200.0)
    seed_food("2026-06-03", 1000.0, 300.0)
    seed_bio("2026-06-02", %{"sleep_minutes" => 400})
    seed_bio("2026-06-03", %{"sleep_minutes" => 380})
    seed_bio("2026-06-04", %{"sleep_minutes" => 360})

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "caffeine_mg",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03",
               lag_days: 1
             })

    assert res["n"] == 3
    assert res["lag_days"] == 1

    assert res["series"] == [
             %{"date" => "2026-06-01", "factor" => 100.0, "outcome" => 400.0},
             %{"date" => "2026-06-02", "factor" => 200.0, "outcome" => 380.0},
             %{"date" => "2026-06-03", "factor" => 300.0, "outcome" => 360.0}
           ]

    # perfectly monotonic decrease -> r = -1
    assert res["pearson_r"] == -1.0

    # with lag 0 only 06-02 and 06-03 have both sides -> n = 2 -> guarded
    assert {:ok, res0} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "caffeine_mg",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03"
             })

    assert res0["n"] == 2
    assert res0["error"] == "insufficient_data"
    refute Map.has_key?(res0, "series")
  end

  # ── correlate: pearson ───────────────────────────────────────────────────────

  test "pearson_r is 1.0 on a perfectly correlated series" do
    for {d, i} <- Enum.with_index(~w(2026-06-01 2026-06-02 2026-06-03 2026-06-04 2026-06-05)) do
      seed_food(d, 1000.0 + i * 500.0, 0.0)
      seed_bio(d, %{"sleep_minutes" => 300 + i * 50})
    end

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-05"
             })

    assert res["n"] == 5
    assert res["pearson_r"] == 1.0
    # a non-binary factor gets no on/off groups
    refute Map.has_key?(res, "groups")
  end

  test "zero variance in a series yields pearson_r nil, not a crash" do
    for d <- ~w(2026-06-01 2026-06-02 2026-06-03) do
      seed_food(d, 1000.0, 0.0)
      seed_bio(d, %{"sleep_minutes" => 400})
    end

    seed_food("2026-06-02", 500.0, 0.0)

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03"
             })

    assert res["n"] == 3
    assert res["pearson_r"] == nil
  end

  # ── correlate: regimen ───────────────────────────────────────────────────────

  test "regimen factor derives 0/1 presence and on/off group means with delta" do
    # episode starts 06-03, open-ended; matched case-insensitively
    assert %{"id" => _} =
             Mcp.Health.add_regimen_item("supplement", %{
               "name" => "Examplium Glycinate",
               "started_on" => "2026-06-03"
             })

    seed_bio("2026-06-01", %{"sleep_minutes" => 300})
    seed_bio("2026-06-02", %{"sleep_minutes" => 310})
    seed_bio("2026-06-03", %{"sleep_minutes" => 400})
    seed_bio("2026-06-04", %{"sleep_minutes" => 410})

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "examplium glycinate",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-04"
             })

    assert res["n"] == 4
    assert res["regimen_item"] == "examplium glycinate"
    assert Enum.map(res["series"], & &1["factor"]) == [0, 0, 1, 1]

    assert %{"on" => on, "off" => off, "delta" => delta, "cohens_d" => d} = res["groups"]
    # sample stddev of {400,410} and {300,310} is sqrt(50) -> 7.07;
    # pooled stddev sqrt((50+50)/2) = sqrt(50) -> d = 100/sqrt(50) -> 14.142
    assert on == %{"n" => 2, "mean" => 405.0, "stddev" => 7.07}
    assert off == %{"n" => 2, "mean" => 305.0, "stddev" => 7.07}
    assert delta == 100.0
    assert d == 14.142
    assert res["pearson_r"] > 0.99
  end

  test "a CLOSED episode is off after ended_on; days before started_on are off" do
    assert %{"id" => _} =
             Mcp.Health.add_regimen_item("medication", %{
               "name" => "Samplium",
               "started_on" => "2026-06-02",
               "ended_on" => "2026-06-03"
             })

    for {d, s} <- [
          {"2026-06-01", 100},
          {"2026-06-02", 200},
          {"2026-06-03", 200},
          {"2026-06-04", 100}
        ],
        do: seed_bio(d, %{"sleep_minutes" => s})

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "samplium",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-04"
             })

    assert Enum.map(res["series"], & &1["factor"]) == [0, 1, 1, 0]
    assert res["groups"]["on"] == %{"n" => 2, "mean" => 200.0, "stddev" => 0.0}
    assert res["groups"]["off"] == %{"n" => 2, "mean" => 100.0, "stddev" => 0.0}
    # both groups have zero variance -> pooled stddev 0 -> cohens_d undefined
    assert res["groups"]["cohens_d"] == nil
  end

  # ── correlate: guards ────────────────────────────────────────────────────────

  test "parameter guards: unknown factor/outcome, missing or unknown regimen_item" do
    assert {:error, msg} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "steps",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-02"
             })

    assert msg =~ "unknown factor"

    assert {:error, msg} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "mood",
               from: "2026-06-01",
               to: "2026-06-02"
             })

    assert msg =~ "unknown outcome"

    assert {:error, msg} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-02"
             })

    assert msg =~ "requires regimen_item"

    # an unknown regimen_item is a structured miss, not a bare error string
    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "Unobtainium",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-02"
             })

    assert res == %{
             "error" => "unknown_regimen_item",
             "given" => "Unobtainium",
             "tracked" => []
           }

    assert {:error, msg} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-02",
               lag_days: 99
             })

    assert msg =~ "lag_days"
  end

  test "no data at all is insufficient_data with n=0" do
    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "caffeine_mg",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-05"
             })

    assert res == %{
             "error" => "insufficient_data",
             "factor" => "caffeine_mg",
             "outcome" => "sleep_minutes",
             "from" => "2026-06-01",
             "to" => "2026-06-05",
             "lag_days" => 0,
             "n" => 0,
             "outcome_source" => nil,
             "outcome_sources" => %{}
           }
  end

  # ── biometric outcome sources (never mixed across sources) ───────────────────

  defp seed_bio_src(date, source, attrs) do
    Mcp.Health.upsert_biometric_daily(
      Map.merge(%{"source" => source, "local_date" => date}, attrs),
      provider_compatibility: true
    )
  end

  test "correlate never lets a sparse later-updated row from another source mask the dominant source" do
    days = ~w(2026-06-01 2026-06-02 2026-06-03 2026-06-04 2026-06-05)

    # whoop: dense sleep+hrv across the whole window
    for {d, i} <- Enum.with_index(days) do
      seed_food(d, 1000.0, 0.0)
      seed_bio_src(d, "whoop", %{"sleep_minutes" => 400 + i * 10, "hrv_rmssd_ms" => 50.0 + i})
    end

    # manual: a later-updated, rhr-only row on some days. Under the old
    # max-updated_at collapse this masked whoop's sleep; per-source it must not.
    for d <- ~w(2026-06-02 2026-06-04 2026-06-05) do
      seed_bio_src(d, "manual", %{"rhr_bpm" => 60.0})
    end

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-05"
             })

    # whoop is the only source with sleep data -> it is used, unmasked
    assert res["outcome_source"] == "whoop"
    assert res["outcome_sources"] == %{"whoop" => 5}
    assert res["n"] == 5
    assert Enum.map(res["series"], & &1["outcome"]) == [400, 410, 420, 430, 440]
  end

  test "correlate outcome_sources counts non-nil days per source; dominant source wins" do
    # whoop has rhr on 4 days, withings on 2 days -> whoop dominates rhr
    for d <- ~w(2026-06-01 2026-06-02 2026-06-03 2026-06-04) do
      seed_food(d, 1000.0, 0.0)
      seed_bio_src(d, "whoop", %{"rhr_bpm" => 55.0})
    end

    for d <- ~w(2026-06-01 2026-06-02) do
      seed_bio_src(d, "withings", %{"rhr_bpm" => 60.0})
    end

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "rhr_bpm",
               from: "2026-06-01",
               to: "2026-06-04"
             })

    assert res["outcome_source"] == "whoop"
    assert res["outcome_sources"] == %{"whoop" => 4, "withings" => 2}
    # the used series is whoop's, never withings' offset values
    assert Enum.map(res["series"], & &1["outcome"]) == [55.0, 55.0, 55.0, 55.0]
  end

  test "correlate deterministic alphabetical tie-break on equal day counts" do
    # apex and zeta each report sleep on the same 3 days -> apex wins (alpha)
    for d <- ~w(2026-06-01 2026-06-02 2026-06-03) do
      seed_food(d, 1000.0, 0.0)
      seed_bio_src(d, "zeta", %{"sleep_minutes" => 300})
      seed_bio_src(d, "apex", %{"sleep_minutes" => 500})
    end

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03"
             })

    assert res["outcome_source"] == "apex"
    assert res["outcome_sources"] == %{"apex" => 3, "zeta" => 3}
    assert Enum.map(res["series"], & &1["outcome"]) == [500, 500, 500]
  end

  test "correlate source pins the series; a metric the source never reports errors clearly" do
    for {d, i} <- Enum.with_index(~w(2026-06-01 2026-06-02 2026-06-03)) do
      seed_food(d, 1000.0, 0.0)
      seed_bio_src(d, "whoop", %{"sleep_minutes" => 400 + i * 10})
      seed_bio_src(d, "manual", %{"rhr_bpm" => 60.0 + i})
    end

    # pin manual for rhr -> uses manual's values
    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "rhr_bpm",
               from: "2026-06-01",
               to: "2026-06-03",
               source: "manual"
             })

    assert res["outcome_source"] == "manual"
    assert Enum.map(res["series"], & &1["outcome"]) == [60.0, 61.0, 62.0]

    # manual never reports sleep_minutes -> clear error envelope, listing sources
    assert {:error, msg} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03",
               source: "manual"
             })

    assert msg =~ "no sleep_minutes data from source 'manual' in this window"
    assert msg =~ "whoop"
  end

  test "daily_factors flags per-day conflicts and reports the used source" do
    # rhr: whoop on all 3 days, withings on day 2 only (conflict on day 2)
    for {d, i} <- Enum.with_index(~w(2026-06-01 2026-06-02 2026-06-03)) do
      seed_bio_src(d, "whoop", %{"rhr_bpm" => 55.0 + i})
    end

    seed_bio_src("2026-06-02", "withings", %{"rhr_bpm" => 62.0})

    assert {:ok, %{"days" => [d1, d2, d3], "outcome_sources" => meta}} =
             call_tool(Tools.InsightsDailyFactors, %{from: "2026-06-01", to: "2026-06-03"})

    # whoop dominates rhr (3 days vs 1) -> flat value is whoop's on every day
    assert meta["rhr_bpm"] == %{"whoop" => 3, "withings" => 1, "used" => "whoop"}
    assert d1["rhr_bpm"] == 55.0
    assert d2["rhr_bpm"] == 56.0
    assert d3["rhr_bpm"] == 57.0

    # only the conflicting day carries a conflicts map with BOTH values
    refute Map.has_key?(d1, "conflicts")
    assert d2["conflicts"] == %{"rhr_bpm" => %{"whoop" => 56.0, "withings" => 62.0}}
    refute Map.has_key?(d3, "conflicts")
  end

  test "daily_factors source pin drops metrics the pinned source never reports" do
    seed_bio_src("2026-06-01", "whoop", %{"sleep_minutes" => 400, "rhr_bpm" => 55.0})
    seed_bio_src("2026-06-01", "manual", %{"rhr_bpm" => 60.0})

    assert {:ok, %{"days" => [d1], "outcome_sources" => meta}} =
             call_tool(Tools.InsightsDailyFactors, %{
               from: "2026-06-01",
               to: "2026-06-01",
               source: "manual"
             })

    # manual reports rhr (from manual, not whoop) but never sleep_minutes
    assert d1["rhr_bpm"] == 60.0
    refute Map.has_key?(d1, "sleep_minutes")
    assert meta["rhr_bpm"]["used"] == "manual"
    refute Map.has_key?(meta, "sleep_minutes")
    # both sources reported rhr that day -> still surfaced as a conflict
    assert d1["conflicts"] == %{"rhr_bpm" => %{"whoop" => 55.0, "manual" => 60.0}}
  end

  # ── statistics: Fisher CI, signal rubric, group stats ────────────────────────

  test "fisher_ci95 matches the closed form and guards its domain" do
    # r = 0.5, n = 12: z = atanh(0.5), se = 1/3
    # -> [tanh(z - 1.96/3), tanh(z + 1.96/3)] = [-0.104, 0.834]
    assert Mcp.Insights.fisher_ci95(0.5, 12) == [-0.104, 0.834]

    # undefined outside n >= 4 and |r| < 1 (atanh diverges at +-1), or r nil
    assert Mcp.Insights.fisher_ci95(0.5, 3) == nil
    assert Mcp.Insights.fisher_ci95(1.0, 10) == nil
    assert Mcp.Insights.fisher_ci95(-1.0, 10) == nil
    assert Mcp.Insights.fisher_ci95(nil, 10) == nil
  end

  test "signal classification boundaries" do
    # no CI, or a CI including 0 (bounds inclusive) -> none regardless of r
    assert Mcp.Insights.classify_signal(nil, 0.9) == "undetermined"
    assert Mcp.Insights.classify_signal([-0.1, 0.5], 0.25) == "none"
    assert Mcp.Insights.classify_signal([0.0, 0.5], 0.25) == "none"
    assert Mcp.Insights.classify_signal([-0.5, 0.0], -0.25) == "none"

    # CI excludes 0 -> classify by |r|: weak < 0.3 <= moderate < 0.6 <= strong
    assert Mcp.Insights.classify_signal([0.05, 0.5], 0.299) == "weak"
    assert Mcp.Insights.classify_signal([0.05, 0.55], 0.3) == "moderate"
    assert Mcp.Insights.classify_signal([0.1, 0.8], 0.599) == "moderate"
    assert Mcp.Insights.classify_signal([0.2, 0.9], 0.6) == "strong"
    assert Mcp.Insights.classify_signal([-0.9, -0.2], -0.7) == "strong"
  end

  test "correlate reports r_ci95 (closed-form Fisher) and a CI-derived signal" do
    # xs = 1000..3000 step 500, ys = [300, 350, 320, 380, 360] -> r = 0.7426;
    # n = 5, se = 1/sqrt(2): CI = [-0.405, 0.982] -> includes 0 -> signal none
    ys = [300, 350, 320, 380, 360]

    for {d, i} <- Enum.with_index(~w(2026-06-01 2026-06-02 2026-06-03 2026-06-04 2026-06-05)) do
      seed_food(d, 1000.0 + i * 500.0, 0.0)
      seed_bio(d, %{"sleep_minutes" => Enum.at(ys, i)})
    end

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-05"
             })

    assert res["pearson_r"] == 0.7426
    assert res["r_ci95"] == [-0.405, 0.982]
    assert res["signal"] == "none"
  end

  test "a perfect correlation has no Fisher CI (|r| = 1) and therefore signal undetermined" do
    for {d, i} <- Enum.with_index(~w(2026-06-01 2026-06-02 2026-06-03 2026-06-04 2026-06-05)) do
      seed_food(d, 1000.0 + i * 500.0, 0.0)
      seed_bio(d, %{"sleep_minutes" => 300 + i * 50})
    end

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-05"
             })

    assert res["pearson_r"] == 1.0
    refute Map.has_key?(res, "r_ci95")
    assert res["signal"] == "undetermined"
  end

  test "groups carry per-group stddev and cohens_d" do
    assert %{"id" => _} =
             Mcp.Health.add_regimen_item("supplement", %{
               "name" => "Placebine",
               "started_on" => "2026-06-03"
             })

    # off = {300, 310} (sd 7.07), on = {400, 410, 420} (sd 10.0);
    # pooled sd = sqrt((2*100 + 1*50)/3) -> d = (410 - 305)/9.1287 = 11.502
    for {d, s} <- [
          {"2026-06-01", 300},
          {"2026-06-02", 310},
          {"2026-06-03", 400},
          {"2026-06-04", 410},
          {"2026-06-05", 420}
        ],
        do: seed_bio(d, %{"sleep_minutes" => s})

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "placebine",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-05"
             })

    assert res["groups"]["on"] == %{"n" => 3, "mean" => 410.0, "stddev" => 10.0}
    assert res["groups"]["off"] == %{"n" => 2, "mean" => 305.0, "stddev" => 7.07}
    assert res["groups"]["delta"] == 105.0
    assert res["groups"]["cohens_d"] == 11.502

    # r = 0.9907 -> CI [0.861, 0.999] excludes 0 and |r| >= 0.6 -> strong
    assert res["r_ci95"] == [0.861, 0.999]
    assert res["signal"] == "strong"
  end

  test "a single-member group yields nil stddev and nil cohens_d" do
    assert %{"id" => _} =
             Mcp.Health.add_regimen_item("supplement", %{
               "name" => "Mockium",
               "started_on" => "2026-06-04"
             })

    for {d, s} <- [
          {"2026-06-01", 300},
          {"2026-06-02", 310},
          {"2026-06-03", 320},
          {"2026-06-04", 410}
        ],
        do: seed_bio(d, %{"sleep_minutes" => s})

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "mockium",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-04"
             })

    assert res["groups"]["on"] == %{"n" => 1, "mean" => 410.0, "stddev" => nil}
    assert res["groups"]["off"] == %{"n" => 3, "mean" => 310.0, "stddev" => 10.0}
    assert res["groups"]["cohens_d"] == nil
  end

  # ── truncation flags (the :insights_source_cap test seam) ────────────────────

  test "a source returning exactly its cap is flagged truncated in both tools" do
    Application.put_env(:mcp, :insights_source_cap, 2)
    on_exit(fn -> Application.delete_env(:mcp, :insights_source_cap) end)

    # biometrics: 3 days seeded but the capped read returns only 2 rows
    for {d, i} <- Enum.with_index(~w(2026-06-01 2026-06-02 2026-06-03)) do
      seed_food(d, 1000.0 + i, 0.0)
      seed_bio(d, %{"sleep_minutes" => 400 + i})
    end

    # activity: exactly 2 events == cap (the cautious exact-cap case)
    seed_activity("2026-06-01", 300, 0)
    seed_activity("2026-06-02", 200, 1)

    assert {:ok, df} =
             call_tool(Tools.InsightsDailyFactors, %{from: "2026-06-01", to: "2026-06-03"})

    assert df["truncated"] == ["activity", "biometrics"]
    # the truncation is real: the oldest biometric day fell off the capped read
    assert [d1 | _] = df["days"]
    refute Map.has_key?(d1, "sleep_minutes")

    # correlate carries the same flag — even on the insufficient_data path,
    # which is exactly when the caller must know the window was too dense
    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "kcal",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03"
             })

    assert res["error"] == "insufficient_data"
    assert res["truncated"] == ["activity", "biometrics"]
  end

  test "a regimen item list returning exactly its cap flags regimen as truncated" do
    Application.put_env(:mcp, :insights_source_cap, 2)
    on_exit(fn -> Application.delete_env(:mcp, :insights_source_cap) end)

    for name <- ["Examplium Glycinate", "Samplium"] do
      assert %{"id" => _} =
               Mcp.Health.add_regimen_item("supplement", %{
                 "name" => name,
                 "started_on" => "2026-06-01"
               })
    end

    # one bio row stays under the cap so only the regimen read is flagged
    seed_bio("2026-06-01", %{"sleep_minutes" => 400})

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "samplium",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-03"
             })

    assert res["truncated"] == ["regimen"]
  end

  # ── regimen discovery: unknown item returns the tracked vocabulary ───────────

  test "unknown regimen item returns the tracked item names across both kinds" do
    assert %{"id" => _} =
             Mcp.Health.add_regimen_item("supplement", %{
               "name" => "Examplium Glycinate",
               "started_on" => "2026-06-01"
             })

    assert %{"id" => _} =
             Mcp.Health.add_regimen_item("medication", %{
               "name" => "Samplium",
               "started_on" => "2026-05-01",
               "ended_on" => "2026-05-10"
             })

    assert {:ok, res} =
             call_tool(Tools.InsightsCorrelate, %{
               factor: "regimen",
               regimen_item: "Examplium Citrate",
               outcome: "sleep_minutes",
               from: "2026-06-01",
               to: "2026-06-04"
             })

    assert res == %{
             "error" => "unknown_regimen_item",
             "given" => "Examplium Citrate",
             "tracked" => ["Examplium Glycinate", "Samplium"]
           }
  end

  # ── leap-year window (366 days) ──────────────────────────────────────────────

  test "a 366-day leap-year window keeps its oldest weight point" do
    days = Date.range(~D[2024-01-01], ~D[2024-12-31])
    assert Enum.count(days) == 366

    for d <- days, do: seed_weight(Date.to_iso8601(d), 80.0)

    assert {:ok, %{"days" => out}} =
             call_tool(Tools.InsightsDailyFactors, %{from: "2024-01-01", to: "2024-12-31"})

    assert length(out) == 366
    # under the old 365 cap the OLDEST point fell off the merged series
    assert hd(out) == %{"date" => "2024-01-01", "weight_kg" => 80.0}
    assert List.last(out) == %{"date" => "2024-12-31", "weight_kg" => 80.0}
  end
end
