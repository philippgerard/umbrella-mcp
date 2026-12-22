defmodule Mcp.Insights.DiscoveryV2Test do
  use ExUnit.Case, async: true

  alias Mcp.Insights.DiscoveryV2

  test "returns the stable aggregate contract and held-out recurring evidence" do
    xs = innovations(365, 11)
    noise = innovations(365, 29)
    ys = Enum.zip_with(xs, noise, &(&1 + 0.08 * &2))

    result = DiscoveryV2.scan(matrix(xs, ys))

    assert %{
             "algorithm_version" => "patterns-v2",
             "evidence_model_version" => 2,
             "candidates" => [candidate],
             "evaluations" => [evaluation],
             "readiness" => %{
               "status" => "ready",
               "declared_hypotheses" => 1,
               "eligible_hypotheses" => 1
             },
             "feature_coverage" => coverage,
             "rejection_funnel" => funnel,
             "warnings" => []
           } = result

    assert candidate["evidence_state"] == "recurring"
    assert candidate["evidence_model_version"] == 2
    assert candidate["training"]["status"] == "training_passed"
    assert candidate["holdout"]["status"] == "holdout_passed"

    assert candidate["adjusted_spearman_r"] ==
             candidate["training"]["adjusted_spearman_r"]

    assert candidate["adjusted_level_spearman_r"] ==
             candidate["training"]["adjusted_level_spearman_r"]

    assert candidate["spearman_r"] == candidate["training"]["raw_spearman_r"]

    assert if(candidate["direction"] == "positive",
             do: candidate["adjusted_spearman_r"] > 0,
             else: candidate["adjusted_spearman_r"] < 0
           )

    assert candidate["replication_input"]["semantic_fingerprint"] ==
             candidate["semantic_fingerprint"]

    assert evaluation["decision"] == "hit"
    assert evaluation["semantic_fingerprint"] == candidate["semantic_fingerprint"]
    assert evaluation["readiness"] == candidate["readiness"]
    assert result["readiness"]["thresholds"]["min_pairs"] == 92
    assert coverage["test.factor"]["sources"] == ["test.factor"]
    assert funnel["eligibility"]["eligible"] == 1
    assert funnel["training"]["training_passed"] == 1
    assert funnel["holdout"]["holdout_passed"] == 1
  end

  test "rejected hypotheses retain aggregate readiness and the thresholds used by the scan" do
    xs = Enum.to_list(1..365)
    result = DiscoveryV2.scan(matrix(xs, xs), min_pairs: 366, min_holdout_pairs: 30)

    assert result["readiness"]["status"] == "not_ready"
    assert result["readiness"]["eligible_hypotheses"] == 0
    assert result["readiness"]["thresholds"]["min_pairs"] == 366
    assert result["readiness"]["thresholds"]["min_holdout_pairs"] == 30
    assert result["readiness"]["thresholds"]["min_coverage"] == 0.25
    assert result["candidates"] == []
    assert result["rejection_funnel"]["eligibility"]["insufficient_full_pairs"] == 1

    assert [%{"decision" => "not_evaluable", "reason" => "insufficient_full_pairs"} = evaluation] =
             result["evaluations"]

    assert evaluation["readiness"] == %{
             "n" => 365,
             "coverage" => 1.0,
             "training_n" => 274,
             "holdout_n" => 91,
             "covered_months" => 12,
             "first_half_n" => 183,
             "second_half_n" => 182,
             "factor_source_observed_n" => 365,
             "outcome_source_observed_n" => 365,
             "factor_sources" => ["test.factor"],
             "outcome_sources" => ["test.outcome"]
           }
  end

  test "a training-only relationship remains tentative rather than recurring" do
    xs = innovations(365, 101)
    independent = innovations(365, 211)

    ys =
      Enum.zip_with(xs, independent, fn x, independent_y -> x + 0.03 * independent_y end)
      |> Enum.with_index()
      |> Enum.map(fn {training_y, index} ->
        if index <= 273, do: training_y, else: Enum.at(independent, index)
      end)

    result = DiscoveryV2.scan(matrix(xs, ys))

    assert [%{"evidence_state" => "tentative", "holdout" => holdout}] =
             result["candidates"]

    refute holdout["status"] == "holdout_passed"
    assert result["rejection_funnel"]["training"]["training_passed"] == 1
  end

  test "a source switch is not evaluable and cannot become a comparable miss" do
    xs = innovations(365, 31)
    ys = Enum.map(xs, &(&1 * 2.0))
    baseline = DiscoveryV2.scan(matrix(xs, ys))
    [baseline_evaluation] = baseline["evaluations"]

    switched =
      matrix(xs, ys,
        factor_source: fn index -> if index < 200, do: "test.factor", else: "replacement" end
      )

    prior = %{
      baseline_evaluation["semantic_fingerprint"] => %{
        "direction" => "positive",
        "n" => 365,
        "coverage" => 1.0,
        "factor_sources" => ["test.factor"],
        "outcome_sources" => ["test.outcome"]
      }
    }

    result = DiscoveryV2.scan(switched, prior_evidence: prior)

    assert result["candidates"] == []

    assert [
             %{
               "decision" => "not_evaluable",
               "reason" => "factor_source_changed",
               "factor_sources" => ["replacement", "test.factor"]
             }
           ] = result["evaluations"]

    assert result["rejection_funnel"]["eligibility"]["factor_source_changed"] == 1
  end

  test "prior evidence produces literal comparable misses and contradictions" do
    seed = DiscoveryV2.scan(matrix(innovations(365, 3), innovations(365, 3)))
    [seed_evaluation] = seed["evaluations"]

    prior = %{
      seed_evaluation["semantic_fingerprint"] => %{
        "direction" => "positive",
        "n" => 365,
        "coverage" => 1.0,
        "factor_sources" => ["test.factor"],
        "outcome_sources" => ["test.outcome"]
      }
    }

    independent =
      DiscoveryV2.scan(matrix(innovations(365, 41), innovations(365, 97)),
        prior_evidence: prior
      )

    assert [%{"decision" => "comparable_miss"}] = independent["evaluations"]

    xs = innovations(365, 53)

    contradiction =
      DiscoveryV2.scan(matrix(xs, Enum.map(xs, &(-&1))), prior_evidence: prior)

    assert [%{"decision" => "contradiction", "direction" => "negative"}] =
             contradiction["evaluations"]
  end

  test "a stable provider replacement is explicitly neutral rather than a miss" do
    xs = innovations(365, 71)
    baseline = DiscoveryV2.scan(matrix(xs, Enum.map(xs, &(&1 * 2.0))))
    [evaluation] = baseline["evaluations"]

    prior = %{
      evaluation["semantic_fingerprint"] => %{
        "direction" => "positive",
        "n" => 365,
        "coverage" => 1.0,
        "factor_sources" => ["test.factor"],
        "outcome_sources" => ["test.outcome"]
      }
    }

    switched =
      DiscoveryV2.scan(
        matrix(xs, Enum.map(xs, &(&1 * 2.0)), factor_source: fn _ -> "replacement" end),
        prior_evidence: prior
      )

    assert [%{"decision" => "not_evaluable", "reason" => "factor_source_changed"}] =
             switched["evaluations"]
  end

  test "provenance is preserved exactly when bounded and oversized provenance is dropped" do
    xs = [1.0, 2.0]
    ys = [2.0, 4.0]
    valid_source = "Health.Source:V2_1-"

    valid =
      DiscoveryV2.scan(matrix(xs, ys, factor_source: fn _index -> valid_source end))

    assert valid["feature_coverage"]["test.factor"]["sources"] == [valid_source]
    assert [%{"factor_sources" => [^valid_source]}] = valid["evaluations"]

    oversized_source = String.duplicate("x", 65_536)

    invalid =
      DiscoveryV2.scan(matrix(xs, ys, factor_source: fn _index -> oversized_source end))

    assert invalid["feature_coverage"]["test.factor"]["sources"] == []
    assert [%{"factor_sources" => []}] = invalid["evaluations"]
    refute Jason.encode!(invalid) =~ oversized_source

    many =
      DiscoveryV2.scan(
        matrix(Enum.to_list(1..20), Enum.to_list(21..40),
          factor_source: fn index -> "source-#{index}" end
        )
      )

    assert length(many["feature_coverage"]["test.factor"]["sources"]) == 16
    assert [%{"factor_sources" => factor_sources}] = many["evaluations"]
    assert length(factor_sources) == 16

    ready_xs = innovations(365, 501)
    ready = DiscoveryV2.scan(matrix(ready_xs, Enum.map(ready_xs, &(&1 * 2.0))))
    [ready_evaluation] = ready["evaluations"]

    with_invalid_prior =
      DiscoveryV2.scan(matrix(ready_xs, Enum.map(ready_xs, &(&1 * 2.0))),
        prior_evidence: %{
          ready_evaluation["semantic_fingerprint"] => %{
            "direction" => "positive",
            "n" => 365,
            "coverage" => 1.0,
            "factor_sources" => [oversized_source],
            "outcome_sources" => ["test.outcome"]
          }
        }
      )

    assert [%{"decision" => "not_evaluable"}] = with_invalid_prior["evaluations"]
    refute Jason.encode!(with_invalid_prior) =~ oversized_source
  end

  test "a travel-day factor intentionally skips self-adjustment without limiting readiness" do
    travel =
      innovations(365, 307)
      |> Enum.map(fn value -> if value >= 0.0, do: 1.0, else: 0.0 end)

    noise = innovations(365, 401)

    outcome =
      Enum.zip_with(travel, noise, fn travel_day, jitter ->
        (travel_day * 2.0 - 1.0) * 10.0 + jitter * 0.01
      end)

    result = DiscoveryV2.scan(travel_matrix(travel, outcome))

    assert result["readiness"]["status"] == "ready"
    assert result["warnings"] == []

    assert [candidate] = result["candidates"]
    assert candidate["factor"] == "location.travel_day"
    assert candidate["training"]["travel_adjusted"] == false
    assert candidate["holdout"]["travel_adjusted"] == false
  end

  test "one arithmetic-unsafe hypothesis is neutral and does not fail the scan family" do
    xs = innovations(365, 601)
    noise = innovations(365, 607)
    ys = Enum.zip_with(xs, noise, &(&1 + 0.08 * &2))

    poisoned =
      xs
      |> matrix(ys)
      |> add_poisoned_factor()

    result = DiscoveryV2.scan(poisoned)

    assert Enum.any?(result["candidates"], &(&1["factor"] == "test.factor"))

    assert Enum.any?(result["evaluations"], fn evaluation ->
             evaluation["factor"] == "poison.factor" and
               evaluation["decision"] == "not_evaluable" and
               evaluation["reason"] == "unsafe_observation"
           end)

    assert result["rejection_funnel"]["training"]["unsafe_observation"] == 1
    assert result["rejection_funnel"]["training"]["training_passed"] == 1
  end

  defp matrix(xs, ys, opts \\ []) do
    factor_source = Keyword.get(opts, :factor_source, fn _index -> "test.factor" end)

    days =
      Enum.zip(xs, ys)
      |> Enum.with_index()
      |> Enum.map(fn {{x, y}, index} ->
        %{
          "date" => Date.add(~D[2025-01-01], index) |> Date.to_iso8601(),
          "features" => %{
            "test.factor" => %{"value" => x, "source" => factor_source.(index)},
            "test.outcome" => %{"value" => y, "source" => "test.outcome"}
          }
        }
      end)

    %{
      "from" => "2025-01-01",
      "to" => "2025-12-31",
      "days" => days,
      "definitions" => [
        %{
          "id" => "test.factor",
          "domain" => "test",
          "label" => "Factor",
          "kind" => "continuous",
          "roles" => ["factor"],
          "alignment" => "calendar_day",
          "allowed_lags" => [0]
        },
        %{
          "id" => "test.outcome",
          "domain" => "test",
          "label" => "Outcome",
          "kind" => "continuous",
          "roles" => ["outcome"],
          "alignment" => "calendar_day",
          "allowed_lags" => [0]
        }
      ],
      "sources_skipped" => [],
      "truncated" => []
    }
  end

  defp travel_matrix(travel, outcome) do
    days =
      Enum.zip(travel, outcome)
      |> Enum.with_index()
      |> Enum.map(fn {{travel_day, outcome_value}, index} ->
        %{
          "date" => Date.add(~D[2025-01-01], index) |> Date.to_iso8601(),
          "features" => %{
            "location.travel_day" => %{
              "value" => travel_day,
              "source" => "environment.locations"
            },
            "test.outcome" => %{"value" => outcome_value, "source" => "test.outcome"}
          }
        }
      end)

    %{
      "from" => "2025-01-01",
      "to" => "2025-12-31",
      "days" => days,
      "definitions" => [
        %{
          "id" => "location.travel_day",
          "domain" => "location",
          "label" => "Travel day",
          "kind" => "binary",
          "roles" => ["factor"],
          "alignment" => "calendar_day",
          "allowed_lags" => [0]
        },
        %{
          "id" => "test.outcome",
          "domain" => "test",
          "label" => "Outcome",
          "kind" => "continuous",
          "roles" => ["outcome"],
          "alignment" => "calendar_day",
          "allowed_lags" => [0]
        }
      ],
      "sources_skipped" => [],
      "truncated" => []
    }
  end

  defp add_poisoned_factor(matrix) do
    days =
      matrix["days"]
      |> Enum.with_index()
      |> Enum.map(fn {day, index} ->
        value = if index == 0, do: 1.0e308, else: index * 1.0

        put_in(day, ["features", "poison.factor"], %{
          "value" => value,
          "source" => "provider.poison"
        })
      end)

    definition = %{
      "id" => "poison.factor",
      "domain" => "test",
      "label" => "Poisoned factor",
      "kind" => "continuous",
      "roles" => ["factor"],
      "alignment" => "calendar_day",
      "allowed_lags" => [0]
    }

    %{matrix | "days" => days, "definitions" => matrix["definitions"] ++ [definition]}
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
