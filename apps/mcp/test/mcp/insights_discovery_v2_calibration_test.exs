defmodule Mcp.Insights.DiscoveryV2CalibrationTest do
  use ExUnit.Case, async: true

  alias Mcp.Insights.DiscoveryV2

  @days 365

  test "deterministic null calibration rejects IID, persistence, random walks, trend, and seasonality" do
    trial_count = calibration_trials()

    designs = [
      {:iid, &iid_null/1},
      {:persistent, &persistent_null/1},
      {:random_walk, &random_walk_null/1},
      {:common_trend, &common_trend_null/1},
      {:common_annual, &common_annual_null/1}
    ]

    summaries =
      Map.new(designs, fn {name, generator} ->
        outcomes =
          for trial <- 1..trial_count do
            {xs, ys} = generator.(trial)
            result = DiscoveryV2.scan(matrix(xs, ys))
            {length(result["candidates"]), recurring_count(result)}
          end

        surfaced = Enum.sum(Enum.map(outcomes, &elem(&1, 0)))
        recurring = Enum.sum(Enum.map(outcomes, &elem(&1, 1)))

        assert surfaced <= max(2, ceil(trial_count * 0.08)),
               "#{name} surfaced #{surfaced}/#{trial_count} null relationships"

        assert recurring <= max(1, ceil(trial_count * 0.03)),
               "#{name} confirmed #{recurring}/#{trial_count} null relationships"

        {name, %{surfaced: surfaced, recurring: recurring}}
      end)

    report("single_hypothesis", trial_count, summaries)
  end

  test "strong stationary effects are detected in both temporal segments without robust first-scan labels" do
    trial_count = calibration_trials()

    results =
      for trial <- 1..trial_count do
        xs = innovations(@days, trial * 71 + 5)
        noise = innovations(@days, trial * 131 + 17)
        ys = Enum.zip_with(xs, noise, &(&1 + 0.12 * &2))
        DiscoveryV2.scan(matrix(xs, ys))
      end

    recurring = Enum.sum(Enum.map(results, &recurring_count/1))

    assert recurring >= floor(trial_count * 0.9),
           "only #{recurring}/#{trial_count} strong planted relationships replicated"

    refute Enum.any?(results, fn result ->
             Enum.any?(result["candidates"], &(&1["evidence_state"] == "robust"))
           end)

    report("planted", trial_count, %{recurring: recurring})
  end

  test "scan-wide max-t calibration controls a nine-hypothesis null family" do
    trial_count = calibration_trials()

    outcomes =
      for trial <- 1..trial_count do
        result = DiscoveryV2.scan(multi_hypothesis_matrix(trial))
        {length(result["candidates"]), recurring_count(result)}
      end

    surfaced = Enum.sum(Enum.map(outcomes, &elem(&1, 0)))
    recurring = Enum.sum(Enum.map(outcomes, &elem(&1, 1)))

    assert surfaced <= max(2, ceil(trial_count * 0.08)),
           "multi-hypothesis null surfaced candidates in #{surfaced}/#{trial_count} scans"

    assert recurring <= max(1, ceil(trial_count * 0.03)),
           "multi-hypothesis null confirmed candidates in #{recurring}/#{trial_count} scans"

    report("nine_hypothesis", trial_count, %{surfaced: surfaced, recurring: recurring})
  end

  defp iid_null(trial) do
    {
      innovations(@days, trial * 23 + 1),
      innovations(@days, trial * 31 + 7)
    }
  end

  defp persistent_null(trial) do
    {
      ar1(@days, trial * 37 + 1, 0.9),
      ar1(@days, trial * 53 + 7, 0.9)
    }
  end

  defp random_walk_null(trial) do
    {
      random_walk(@days, trial * 61 + 3),
      random_walk(@days, trial * 83 + 11)
    }
  end

  defp common_trend_null(trial) do
    xs = innovations(@days, trial * 97 + 13)
    ys = innovations(@days, trial * 109 + 19)

    {
      Enum.with_index(xs, fn value, index -> value + index * 0.04 end),
      Enum.with_index(ys, fn value, index -> value + index * 0.05 end)
    }
  end

  defp common_annual_null(trial) do
    xs = innovations(@days, trial * 127 + 23)
    ys = innovations(@days, trial * 149 + 29)

    {
      Enum.with_index(xs, fn value, index ->
        value + 4.0 * :math.sin(2.0 * :math.pi() * index / 365.2425)
      end),
      Enum.with_index(ys, fn value, index ->
        value + 5.0 * :math.sin(2.0 * :math.pi() * index / 365.2425)
      end)
    }
  end

  defp ar1(count, seed, coefficient) do
    innovations(count, seed)
    |> Enum.map_reduce(0.0, fn innovation, previous ->
      value = coefficient * previous + innovation
      {value, value}
    end)
    |> elem(0)
  end

  defp random_walk(count, seed) do
    innovations(count, seed)
    |> Enum.map_reduce(0.0, fn innovation, previous ->
      value = previous + innovation
      {value, value}
    end)
    |> elem(0)
  end

  defp recurring_count(result) do
    Enum.count(result["candidates"], &(&1["evidence_state"] == "recurring"))
  end

  defp matrix(xs, ys) do
    days =
      Enum.zip(xs, ys)
      |> Enum.with_index()
      |> Enum.map(fn {{x, y}, index} ->
        %{
          "date" => Date.add(~D[2025-01-01], index) |> Date.to_iso8601(),
          "features" => %{
            "calibration.factor" => %{"value" => x, "source" => "calibration.factor"},
            "calibration.outcome" => %{"value" => y, "source" => "calibration.outcome"}
          }
        }
      end)

    %{
      "days" => days,
      "definitions" => [
        %{
          "id" => "calibration.factor",
          "domain" => "calibration",
          "kind" => "continuous",
          "roles" => ["factor"],
          "alignment" => "calendar_day",
          "allowed_lags" => [0]
        },
        %{
          "id" => "calibration.outcome",
          "domain" => "calibration",
          "kind" => "continuous",
          "roles" => ["outcome"],
          "alignment" => "calendar_day",
          "allowed_lags" => [0]
        }
      ]
    }
  end

  defp multi_hypothesis_matrix(trial) do
    factors =
      Map.new(1..3, fn index ->
        {"calibration.factor_#{index}", innovations(@days, trial * (173 + index * 2) + index)}
      end)

    outcomes =
      Map.new(1..3, fn index ->
        {"calibration.outcome_#{index}",
         innovations(@days, trial * (211 + index * 2) + index * 7)}
      end)

    series = Map.merge(factors, outcomes)

    days =
      for day_index <- 0..(@days - 1) do
        features =
          Map.new(series, fn {id, values} ->
            {id, %{"value" => Enum.at(values, day_index), "source" => id}}
          end)

        %{
          "date" => Date.add(~D[2025-01-01], day_index) |> Date.to_iso8601(),
          "features" => features
        }
      end

    definitions =
      Enum.map(Map.keys(factors), &definition(&1, "factor")) ++
        Enum.map(Map.keys(outcomes), &definition(&1, "outcome"))

    %{"days" => days, "definitions" => definitions}
  end

  defp definition(id, role) do
    %{
      "id" => id,
      "domain" => "calibration",
      "kind" => "continuous",
      "roles" => [role],
      "alignment" => "calendar_day",
      "allowed_lags" => [0]
    }
  end

  defp calibration_trials do
    case Integer.parse(System.get_env("PATTERNS_V2_CALIBRATION_TRIALS", "12")) do
      {count, ""} when count > 0 -> count
      _invalid -> 12
    end
  end

  defp report(label, trial_count, summary) do
    if System.get_env("PATTERNS_V2_CALIBRATION_REPORT") == "1" do
      IO.puts("patterns_v2_calibration #{label} trials=#{trial_count} #{inspect(summary)}")
    end
  end

  defp innovations(count, seed) do
    1..count
    |> Enum.map_reduce(seed, fn _index, state ->
      next = rem(state * 1_103_515_245 + 12_345, 2_147_483_648)
      {next / 1_073_741_824 - 1.0, next}
    end)
    |> elem(0)
  end
end
