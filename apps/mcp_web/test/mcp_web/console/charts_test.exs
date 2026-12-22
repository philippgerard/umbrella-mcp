defmodule McpWeb.Console.ChartsTest do
  use ExUnit.Case, async: true

  alias McpWeb.Console.Charts

  describe "month_window/2" do
    test "returns n trailing YYYY-MM labels, oldest first" do
      assert Charts.month_window(~D[2026-07-15], 12) ==
               ~w(2025-08 2025-09 2025-10 2025-11 2025-12 2026-01 2026-02 2026-03 2026-04 2026-05 2026-06 2026-07)
    end

    test "handles year rollover from a January ref" do
      assert Charts.month_window(~D[2026-01-10], 3) == ~w(2025-11 2025-12 2026-01)
    end
  end

  describe "monthly_bars/3" do
    test "zero-fills gaps and normalises bar height to the busiest month" do
      rows = [
        %{month: "2026-07", context: "foodlog", cost_usd: 0.30},
        %{month: "2026-07", context: "zettel", cost_usd: 0.10},
        %{month: "2026-05", context: "foodlog", cost_usd: 0.20}
      ]

      chart = Charts.monthly_bars(rows, ~D[2026-07-10], 12)

      assert length(chart.bars) == 12
      refute chart.empty?
      assert_in_delta chart.max, 0.40, 1.0e-9
      assert_in_delta chart.total, 0.60, 1.0e-9

      jul = Enum.find(chart.bars, &(&1.month == "2026-07"))
      jun = Enum.find(chart.bars, &(&1.month == "2026-06"))
      may = Enum.find(chart.bars, &(&1.month == "2026-05"))

      # July aggregates both contexts and is the tallest bar
      assert_in_delta jul.cost_usd, 0.40, 1.0e-9
      assert jul.h > may.h and may.h > 0.0
      # an untouched month is present but flat
      assert jun.cost_usd == 0.0 and jun.h == 0.0
      # month labels are humanised for the x-axis
      assert jul.short == "Jul"
    end

    test "an empty ledger yields a flagged-empty, non-crashing chart" do
      chart = Charts.monthly_bars([], ~D[2026-07-10], 12)
      assert chart.empty?
      assert length(chart.bars) == 12
      assert Enum.all?(chart.bars, &(&1.h == 0.0))
    end
  end

  describe "year_months/1 + monthly_bars/2 (explicit calendar-year window)" do
    test "year_months/1 lists Jan→Dec of the given year (string or integer)" do
      assert Charts.year_months("2026") ==
               ~w(2026-01 2026-02 2026-03 2026-04 2026-05 2026-06 2026-07 2026-08 2026-09 2026-10 2026-11 2026-12)

      assert Charts.year_months(2025) |> hd() == "2025-01"
      assert Charts.year_months(2025) |> List.last() == "2025-12"
    end

    test "monthly_bars/2 windows to an explicit label list and zero-fills the rest" do
      rows = [
        %{month: "2026-03", context: "foodlog", cost_usd: 0.40},
        # a row outside the requested year is ignored
        %{month: "2027-01", context: "foodlog", cost_usd: 9.99}
      ]

      chart = Charts.monthly_bars(rows, Charts.year_months("2026"))

      assert length(chart.bars) == 12
      refute chart.empty?
      assert chart.range == "2026-01 → 2026-12"
      assert_in_delta chart.max, 0.40, 1.0e-9
      assert_in_delta chart.total, 0.40, 1.0e-9
      assert Enum.all?(chart.bars, &String.starts_with?(&1.month, "2026-"))
    end
  end

  describe "context_donut/1" do
    test "sums per context, biggest first, percentages summing to 100" do
      rows = [
        %{month: "2026-07", context: "foodlog", cost_usd: 0.30},
        %{month: "2026-06", context: "foodlog", cost_usd: 0.10},
        %{month: "2026-07", context: "zettel", cost_usd: 0.10}
      ]

      donut = Charts.context_donut(rows)

      refute donut.empty?
      assert_in_delta donut.total, 0.50, 1.0e-9

      [first, second] = donut.slices
      assert first.context == "foodlog"
      assert_in_delta first.cost_usd, 0.40, 1.0e-9
      assert_in_delta first.pct, 80.0, 1.0e-6
      assert_in_delta second.pct, 20.0, 1.0e-6
      assert_in_delta first.pct + second.pct, 100.0, 1.0e-6

      # arcs tile head-to-tail: slice 1 begins at 12 o'clock (offset 25), slice 2
      # is offset by the running cumulative percentage (25 - 80 = -55), no gap/overlap
      assert first.offset == 25.0
      assert second.offset == -55.0
      # colours cycle the palette head-first
      assert first.colour == hd(Charts.palette())
      assert second.colour == Enum.at(Charts.palette(), 1)
    end

    test "restricts to the given month window when one is passed" do
      rows = [
        %{month: "2026-07", context: "foodlog", cost_usd: 0.30},
        # ancient row, outside the window -> excluded from the share
        %{month: "2020-01", context: "zettel", cost_usd: 5.00}
      ]

      donut = Charts.context_donut(rows, ["2026-06", "2026-07"])
      assert [%{context: "foodlog", pct: pct}] = donut.slices
      assert_in_delta pct, 100.0, 1.0e-6
      assert_in_delta donut.total, 0.30, 1.0e-9
    end

    test "drops zero-cost contexts and flags an all-empty set" do
      assert Charts.context_donut([]).empty?
      assert Charts.context_donut([%{month: "2026-07", context: "x", cost_usd: 0.0}]).empty?
    end
  end
end
