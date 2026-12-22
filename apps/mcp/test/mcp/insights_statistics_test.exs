defmodule Mcp.Insights.StatisticsTest do
  use ExUnit.Case, async: true

  alias Mcp.Insights.{NullInference, Statistics}

  test "midranks average ties and preserve original order" do
    assert Statistics.midranks([30, 10, 20, 10]) == [4.0, 1.5, 3.0, 1.5]
  end

  test "evaluation reports zero variance instead of manufacturing an association" do
    rows =
      for index <- 0..39 do
        %{date: Date.add(~D[2025-01-01], index), factor: 1.0, outcome: index * 1.0}
      end

    assert Statistics.evaluate(rows) == {:error, :zero_variance}
  end

  test "calendar adjustment and prewhitening suppress a shared deterministic trend" do
    x_noise = innovations(240, 17)
    y_noise = innovations(240, 91)

    rows =
      Enum.zip(x_noise, y_noise)
      |> Enum.with_index()
      |> Enum.map(fn {{x, y}, index} ->
        %{
          date: Date.add(~D[2025-01-01], index),
          factor: index * 0.04 + x,
          outcome: index * 0.05 + y
        }
      end)

    assert {:ok, result} = Statistics.evaluate(rows)
    assert result.raw_spearman_r > 0.8
    assert abs(result.adjusted_r) < 0.2
  end

  test "evaluation rejects arithmetic-unsafe factor, outcome, and travel observations" do
    rows =
      for index <- 0..39 do
        %{
          date: Date.add(~D[2025-01-01], index),
          factor: index * 1.0,
          outcome: index * 2.0,
          travel: rem(index, 2) * 1.0
        }
      end

    unsafe_values = [
      {:factor, 1.0e308},
      {:factor, -1.0e308},
      {:outcome, 1.0e308},
      {:travel, -1.0e308},
      {:factor, Integer.pow(10, 400)}
    ]

    for {field, value} <- unsafe_values do
      poisoned = List.update_at(rows, 0, &Map.put(&1, field, value))
      assert Statistics.evaluate(poisoned) == {:error, :unsafe_observation}
    end
  end

  test "max-t inference is deterministic and corrects across the supplied family" do
    xs = innovations(80, 7)
    ys = innovations(80, 13)
    zs = Enum.zip_with(xs, innovations(80, 19), &(&1 + 0.05 * &2))

    family = [
      %{key: :null, xs: xs, ys: ys, observed: Statistics.pearson(xs, ys)},
      %{key: :signal, xs: xs, ys: zs, observed: Statistics.pearson(xs, zs)}
    ]

    first = NullInference.max_t(family, shifts: 63)
    second = NullInference.max_t(family, shifts: 63)

    assert first == second
    assert first.shifts == 63
    assert first.p_values.signal <= 0.05
    assert first.p_values.null > first.p_values.signal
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
