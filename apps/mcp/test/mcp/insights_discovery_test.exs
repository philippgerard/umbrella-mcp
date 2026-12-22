defmodule Mcp.Insights.DiscoveryTest do
  use ExUnit.Case, async: true

  alias Mcp.Insights.Discovery

  defp matrix(count, factor_fun, outcome_fun, opts \\ []) do
    start = ~D[2026-01-01]
    lag = Keyword.get(opts, :lag, 0)

    days =
      for index <- 0..(count + max(lag, 0) - 1) do
        date = Date.add(start, index)

        %{
          "date" => Date.to_iso8601(date),
          "test.factor" => factor_fun.(index),
          "test.outcome" => outcome_fun.(index)
        }
        |> drop_nil_values()
      end

    %{
      "days" => days,
      "definitions" => [
        %{
          "id" => "test.factor",
          "domain" => "test",
          "kind" => Keyword.get(opts, :factor_kind, "continuous"),
          "roles" => ["factor"],
          "alignment" => Keyword.get(opts, :factor_alignment, "calendar_day"),
          "allowed_lags" => Keyword.get(opts, :allowed_lags, [lag])
        },
        %{
          "id" => "test.outcome",
          "domain" => "test",
          "kind" => "continuous",
          "roles" => ["outcome"],
          "alignment" => Keyword.get(opts, :outcome_alignment, "calendar_day")
        }
      ],
      "sources_skipped" => []
    }
  end

  test "discovers only declared factor to outcome lags" do
    data = matrix(80, &(&1 * 1.0), &((&1 - 1) * 2.0), lag: 1, allowed_lags: [1])

    assert [%{"factor" => "test.factor", "outcome" => "test.outcome", "lag_days" => 1}] =
             Discovery.scan(data)
  end

  test "calendar-day factors cannot target a wake-day outcome on the same day" do
    data =
      matrix(80, &(&1 * 1.0), &(&1 * 2.0),
        lag: 1,
        allowed_lags: [0, 1],
        outcome_alignment: "wake_day"
      )

    assert [%{"lag_days" => 1}] = Discovery.scan(data)
  end

  test "requires at least thirty paired days" do
    data = matrix(29, &(&1 * 1.0), &(&1 * 2.0))
    assert Discovery.scan(data) == []
  end

  test "missing observations reduce n and are never zero-filled" do
    data =
      matrix(
        60,
        fn index -> if rem(index, 2) == 0, do: index * 1.0 end,
        &(&1 * 2.0)
      )

    assert [%{"n" => 30}] = Discovery.scan(data)
  end

  test "binary exposures require at least ten days in both groups" do
    sparse_on =
      matrix(40, fn index -> if index < 4, do: 1, else: 0 end, &(&1 * 1.0), factor_kind: "binary")

    assert Discovery.scan(sparse_on) == []

    balanced =
      matrix(
        40,
        fn index -> rem(index, 2) end,
        fn index -> rem(index, 2) * 10.0 end,
        factor_kind: "binary"
      )

    assert [%{"groups" => %{"off" => %{"n" => 20}, "on" => %{"n" => 20}}}] =
             Discovery.scan(balanced)
  end

  test "rejects an outlier-driven Pearson direction that disagrees with Spearman" do
    data =
      matrix(
        40,
        &(&1 * 1.0),
        fn
          39 -> -100_000.0
          index -> index * 1.0
        end
      )

    assert Discovery.scan(data) == []
  end

  test "does not surface a relationship whose two chronological halves reverse" do
    data =
      matrix(
        60,
        &(&1 * 1.0),
        fn index -> if index < 30, do: index * 1.0, else: (90 - index) * 1.0 end
      )

    assert Discovery.scan(data) == []
  end

  defp drop_nil_values(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end
end
