defmodule Mcp.Insights.ReadinessTest do
  use ExUnit.Case, async: true

  alias Mcp.Insights.Readiness

  @start ~D[2025-01-01]
  @training_to ~D[2025-10-01]
  @midpoint ~D[2025-07-02]

  test "threshold snapshots retain effective eligibility settings and exclude other options" do
    defaults = Readiness.threshold_snapshot()

    assert defaults["min_pairs"] == 92
    assert defaults["min_holdout_pairs"] == 24

    assert Readiness.threshold_snapshot(
             min_pairs: 120,
             min_holdout_pairs: 30,
             prior_evidence: %{"not_a_threshold" => true}
           ) == Map.merge(defaults, %{"min_pairs" => 120, "min_holdout_pairs" => 30})

    assert Enum.all?(Map.keys(defaults), &is_binary/1)
  end

  test "default readiness starts at 92 well-spread pairs with a real holdout" do
    pairs = boundary_pairs()
    context = context()

    assert {:error, :insufficient_full_pairs, %{n: 91}} =
             Readiness.hypothesis(List.delete_at(pairs, 0), context)

    assert {:ok, metrics} = Readiness.hypothesis(pairs, context)
    assert metrics.n == 92
    assert metrics.training_n == 68
    assert metrics.holdout_n == 24
    assert metrics.covered_months == 12
  end

  test "clustered observations do not pass the temporal-spread gate" do
    pairs = Enum.map(0..99, &pair(&1, "factor", "outcome"))

    assert {:error, :insufficient_month_spread, _metrics} =
             Readiness.hypothesis(pairs, context(),
               min_training_pairs: 0,
               min_holdout_pairs: 0,
               min_half_pairs: 0
             )
  end

  test "missing and changing source identities are explicit eligibility failures" do
    pairs = boundary_pairs()

    missing = List.update_at(pairs, 20, &Map.put(&1, :factor_source, nil))

    assert {:error, :factor_source_missing, metrics} =
             Readiness.hypothesis(missing, context())

    assert metrics.factor_source_observed_n == 91

    changed = List.update_at(pairs, 20, &Map.put(&1, :outcome_source, "replacement"))

    assert {:error, :outcome_source_changed, %{outcome_sources: ["outcome", "replacement"]}} =
             Readiness.hypothesis(changed, context())
  end

  test "comparability requires 80 percent of prior n, coverage within ten points, and identical known sources" do
    metrics = %{
      n: 100,
      coverage: 0.4,
      factor_source_observed_n: 100,
      outcome_source_observed_n: 100,
      factor_sources: ["factor"],
      outcome_sources: ["outcome"]
    }

    prior = %{
      "n" => 125,
      "coverage" => 0.5,
      "factor_sources" => ["factor"],
      "outcome_sources" => ["outcome"]
    }

    assert Readiness.comparable?(metrics, prior)
    refute Readiness.comparable?(%{metrics | n: 99}, prior)
    refute Readiness.comparable?(%{metrics | coverage: 0.399}, prior)

    refute Readiness.comparable?(
             %{metrics | outcome_sources: ["replacement"]},
             prior
           )

    refute Readiness.comparable?(
             %{metrics | factor_source_observed_n: 99},
             prior
           )
  end

  test "current and prior provenance is code-safe, byte-bounded, and capped at sixteen sources" do
    valid_sources = Enum.map(1..20, &"source-#{&1}")
    oversized = String.duplicate("x", 129)

    sanitized =
      Readiness.sanitize_sources(valid_sources ++ ["unsafe/source", oversized, nil, 42])

    assert length(sanitized) == 16
    assert sanitized == valid_sources |> Enum.sort() |> Enum.take(16)
    refute "unsafe/source" in sanitized
    refute oversized in sanitized

    metrics = %{
      n: 100,
      coverage: 1.0,
      factor_source_observed_n: 100,
      outcome_source_observed_n: 100,
      factor_sources: ["factor"],
      outcome_sources: ["outcome"]
    }

    refute Readiness.comparable?(metrics, %{
             "n" => 100,
             "coverage" => 1.0,
             "factor_sources" => [oversized],
             "outcome_sources" => ["outcome"]
           })

    refute Readiness.comparable?(%{metrics | factor_sources: [oversized]}, %{
             "n" => 100,
             "coverage" => 1.0,
             "factor_sources" => ["factor"],
             "outcome_sources" => ["outcome"]
           })
  end

  defp boundary_pairs do
    indices = Enum.map(0..91, &(&1 * 4)) |> List.replace_at(68, 274)
    Enum.map(indices, &pair(&1, "factor", "outcome"))
  end

  defp pair(index, factor_source, outcome_source) do
    %{
      date: Date.add(@start, index),
      factor: index * 1.0,
      outcome: rem(index * index + 7, 101) * 1.0,
      factor_source: factor_source,
      outcome_source: outcome_source
    }
  end

  defp context do
    %{
      day_count: 365,
      training_to: @training_to,
      midpoint: @midpoint,
      factor_kind: "continuous"
    }
  end
end
