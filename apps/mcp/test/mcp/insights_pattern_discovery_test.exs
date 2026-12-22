defmodule Mcp.Insights.PatternDiscoveryTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Insights.{DiscoveryV2, Features, PatternDiscovery, PatternLedger, Patterns}

  setup do
    owners =
      for repo <- [Mcp.Repos.Insights, Mcp.Repos.Triggers, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_emits = Application.get_env(:mcp, :trigger_emits)
    Application.put_env(:mcp, :trigger_emits, :enabled)

    on_exit(fn ->
      restore_trigger_emits(previous_emits)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "a ready canonical scan persists recurring evidence and never starts robust" do
    assert {:ok, %{"pattern_count" => 1, "patterns" => [first], "authoritative" => true}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    assert first["evidence_state"] == "recurring"
    assert first["confirmation_count"] == 1

    assert {:ok, %{"patterns" => [second]}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    assert second["id"] == first["id"]
    assert second["evidence_state"] == "recurring"
    assert length(Patterns.list_run_evidence(second["last_run_id"])) == 1
    assert length(Patterns.list_candidates()) == 1
  end

  test "a ready travel-day factor scan remains authoritative" do
    assert {:ok,
            %{
              "authoritative" => true,
              "pattern_count" => 1,
              "run" => %{"authoritative" => true, "readiness" => %{"status" => "ready"}}
            }} =
             PatternDiscovery.run(%{},
               feature_source: source(travel_matrix()),
               scanner: &DiscoveryV2.scan/2
             )
  end

  test "partial and non-ready canonical scans retain evidence without moving the projection" do
    assert {:ok, %{"patterns" => [candidate]}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    partial =
      matrix(%{
        "sources_skipped" => [%{"source" => "mood", "reason" => "offline"}]
      })

    assert {:ok, %{"run" => %{"status" => "partial", "authoritative" => false}}} =
             PatternDiscovery.run(%{}, feature_source: source(partial), scanner: scanner())

    assert Patterns.get_candidate(candidate["id"])["last_seen"] == candidate["last_seen"]

    assert {:ok, %{"pattern_count" => 0, "run" => %{"authoritative" => false}}} =
             PatternDiscovery.run(%{},
               feature_source: source(matrix()),
               scanner: not_ready_scanner()
             )

    stored = Patterns.get_candidate(candidate["id"])
    assert stored["evidence_state"] == "recurring"
    assert stored["last_seen"] == candidate["last_seen"]
  end

  test "a custom complete window is diagnostic and cannot create a card" do
    assert {:ok,
            %{
              "pattern_count" => 1,
              "patterns" => [],
              "run" => %{"scan_kind" => "diagnostic", "authoritative" => false}
            }} =
             PatternDiscovery.run(window(), feature_source: source(matrix()), scanner: scanner())

    assert Patterns.list_candidates() == []
    assert [run] = Patterns.list_runs(scan_kind: "diagnostic")

    assert [%{"candidate_id" => nil, "candidate_authoritative" => false}] =
             Patterns.list_run_evidence(run["id"])
  end

  test "truncated matrices record a failed non-authoritative run without evidence" do
    truncated = matrix(%{"truncated" => ["activity"]})

    assert {:error, message} =
             PatternDiscovery.run(%{}, feature_source: source(truncated), scanner: scanner())

    assert message =~ "truncated"
    assert Patterns.list_candidates() == []
    assert run = Patterns.latest_run(scan_kind: "canonical")
    assert run["status"] == "failed"
    assert run["authoritative"] == false
    assert Patterns.list_run_evidence(run["id"]) == []
  end

  test "a first qualifying confirmation emits the aggregate lifecycle payload" do
    assert {:ok, trigger} =
             Mcp.Triggers.create(%{
               name: "pattern-transition",
               event_topic: "insights.pattern.changed",
               action: "echo",
               payload_template: "{{factor}} -> {{outcome}} ({{evidence_state}})"
             })

    assert {:ok, %{"patterns" => [candidate], "transition_count" => 1}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    assert [job] =
             all_enqueued(worker: Mcp.Triggers.FireJob)
             |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))

    assert job.args["subject"] == candidate["fingerprint"]

    assert job.args["payload"] == %{
             "direction" => "positive",
             "effect" => 0.4,
             "evidence_state" => "recurring",
             "factor" => "test.factor",
             "fingerprint" => candidate["fingerprint"],
             "id" => candidate["id"],
             "lag_days" => 0,
             "lifecycle_event" => "first_confirmed",
             "n" => 365,
             "outcome" => "test.outcome",
             "previous_state" => "none"
           }
  end

  test "a new tentative card emits first-confirmed when later evidence qualifies it" do
    assert {:ok, trigger} =
             Mcp.Triggers.create(%{
               name: "later-pattern-transition",
               event_topic: "insights.pattern.changed",
               action: "echo",
               payload_template: "{{previous_state}} -> {{evidence_state}}"
             })

    assert {:ok, %{"patterns" => [tentative], "transition_count" => 0}} =
             PatternDiscovery.run(%{},
               feature_source: source(matrix()),
               scanner: scanner("tentative")
             )

    assert tentative["evidence_state"] == "tentative"

    assert {:ok, %{"patterns" => [confirmed], "transition_count" => 1}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    assert confirmed["id"] == tentative["id"]
    assert confirmed["owner_preference"] == "new"
    assert confirmed["evidence_state"] == "recurring"
    assert List.last(confirmed["history"])["event"] == "changed"

    assert [job] =
             all_enqueued(worker: Mcp.Triggers.FireJob)
             |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))

    assert job.args["payload"]["lifecycle_event"] == "first_confirmed"
    assert job.args["payload"]["previous_state"] == "tentative"
    assert job.args["payload"]["evidence_state"] == "recurring"
  end

  test "source/run disclosures preserve safe provider ids but never raw failure text" do
    secret = "owner-secret path-marker=private/provider.json"

    partial =
      matrix(%{
        "sources_skipped" => [
          %{"source" => "health.biometric_daily:whoop", "reason" => secret}
        ]
      })

    assert {:ok, %{"run" => run}} =
             PatternDiscovery.run(%{}, feature_source: source(partial), scanner: scanner())

    refute inspect(run) =~ "owner-secret"
    refute inspect(run) =~ "private/provider.json"

    assert run["metadata"]["sources_skipped"] == [
             %{"source" => "health.biometric_daily:whoop", "reason" => "error"}
           ]

    assert source =
             Enum.find(
               run["source_aggregates"],
               &(&1["source_name"] == "health.biometric_daily:whoop")
             )

    assert source["state"] == "skipped"
    assert source["reason_code"] == "error"
  end

  test "run sources preserve distinct valid full biometric provenance identifiers" do
    first_source = "a" <> String.duplicate("b", 79)
    second_source = "a" <> String.duplicate("c", 79)
    first_provenance = "health.biometric_daily:#{first_source}"
    second_provenance = "health.biometric_daily:#{second_source}"

    assert Mcp.Health.valid_biometric_source?(first_source)
    assert Mcp.Health.valid_biometric_source?(second_source)
    assert byte_size(first_provenance) <= 128
    assert byte_size(second_provenance) <= 128

    coverage = %{
      "biometric.sleep_minutes" => %{
        "observed_days" => 300,
        "coverage_ratio" => 0.82,
        "latest_observed_date" => "2025-12-31",
        "sources" => [first_provenance]
      },
      "biometric.hrv_rmssd_ms" => %{
        "observed_days" => 280,
        "coverage_ratio" => 0.77,
        "latest_observed_date" => "2025-12-30",
        "sources" => [second_provenance]
      }
    }

    assert {:ok, %{"run" => run}} =
             PatternDiscovery.run(%{},
               feature_source: source(matrix()),
               scanner: scanner_with_coverage(coverage)
             )

    assert Enum.map(run["source_aggregates"], & &1["source_name"]) == [
             first_provenance,
             second_provenance
           ]
  end

  test "successful expected sources without observations are recorded as no history" do
    definition =
      Enum.find(Features.definitions(), &(&1["id"] == "music.scrobbles"))

    empty_music = matrix(%{"definitions" => [definition]})

    assert {:ok, %{"run" => run}} =
             PatternDiscovery.run(%{},
               feature_source: source(empty_music),
               scanner: &DiscoveryV2.scan/2
             )

    assert [source] = run["source_aggregates"]
    assert source["source_name"] == "music.daily_summaries"
    assert source["state"] == "no_history"
    assert source["observed_days"] == 0
    assert source["expected_days"] == 365
    assert source["coverage"] == 0.0

    assert source["details"]["features"]["music.scrobbles"] == %{
             "coverage" => 0.0,
             "last_observed_on" => nil,
             "observed_days" => 0
           }

    skipped_music =
      matrix(%{
        "definitions" => [definition],
        "sources_skipped" => [%{"source" => "music", "reason" => "offline"}]
      })

    assert {:ok, %{"run" => skipped_run}} =
             PatternDiscovery.run(%{},
               feature_source: source(skipped_music),
               scanner: &DiscoveryV2.scan/2
             )

    refute Enum.any?(skipped_run["source_aggregates"], &(&1["state"] == "no_history"))

    assert [%{"source_name" => "music", "state" => "skipped"}] =
             skipped_run["source_aggregates"]
  end

  test "a followed card emits a neutral source-change lifecycle event" do
    assert {:ok, %{"patterns" => [card]}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    assert {:ok, _following} = Patterns.set_preference(card["id"], "following")

    assert {:ok, trigger} =
             Mcp.Triggers.create(%{
               name: "source-change",
               event_topic: "insights.pattern.changed",
               action: "echo",
               payload_template: "{{evidence_state}}"
             })

    assert {:ok, %{"transition_count" => 1, "patterns" => [unchanged]}} =
             PatternDiscovery.run(%{},
               feature_source: source(matrix()),
               scanner: source_change_scanner()
             )

    assert unchanged["evidence_state"] == "recurring"
    assert unchanged["current_evidence"]["factor_sources"] == ["test.factor"]
    assert List.last(unchanged["history"])["event"] == "source_changed"

    assert [job] =
             all_enqueued(worker: Mcp.Triggers.FireJob)
             |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))

    assert job.args["payload"]["lifecycle_event"] == "source_changed"
  end

  test "legacy robust adoption is reported as requalification, never strengthening" do
    assert {:ok, %{"candidates" => [legacy]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "fingerprint" => "legacy-card",
                 "pattern_type" => "correlation",
                 "factor_key" => "test.factor",
                 "outcome_key" => "test.outcome",
                 "lag_days" => 0,
                 "evidence_state" => "robust"
               }
             ])

    assert {:ok, _following} = Patterns.set_preference(legacy["id"], "following")

    assert {:ok, trigger} =
             Mcp.Triggers.create(%{
               name: "legacy-adoption",
               event_topic: "insights.pattern.changed",
               action: "echo",
               payload_template: "{{evidence_state}}"
             })

    assert {:ok, %{"transition_count" => 1, "patterns" => [adopted]}} =
             PatternDiscovery.run(%{}, feature_source: source(matrix()), scanner: scanner())

    assert adopted["id"] == legacy["id"]
    assert adopted["evidence_state"] == "recurring"
    assert List.last(adopted["history"])["event"] == "legacy_requalified"

    assert [job] =
             all_enqueued(worker: Mcp.Triggers.FireJob)
             |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))

    assert job.args["payload"]["lifecycle_event"] == "legacy_requalified"
  end

  test "a direction-flip trigger reports the card's actual prior evidence state" do
    default_to = Date.add(Mcp.Timeline.today_local(), -1)
    seeded_to = Date.add(default_to, -120) |> Date.to_iso8601()
    first_contradiction_to = Date.add(default_to, -60) |> Date.to_iso8601()

    assert {:ok, %{"candidates" => [seed]}} =
             PatternLedger.record(
               ledger_run(seeded_to),
               [ledger_candidate("recurring", "positive")],
               [evaluation()]
             )

    assert {:ok, %{"candidates" => [pending]}} =
             PatternLedger.record(
               ledger_run(first_contradiction_to),
               [ledger_candidate("recurring", "negative")],
               [
                 Map.merge(evaluation(), %{
                   "decision" => "contradiction",
                   "direction" => "negative"
                 })
               ]
             )

    assert pending["id"] == seed["id"]
    assert pending["pending_direction"] == "negative"
    assert {:ok, _following} = Patterns.set_preference(seed["id"], "following")

    assert {:ok, trigger} =
             Mcp.Triggers.create(%{
               name: "direction-flip",
               event_topic: "insights.pattern.changed",
               action: "echo",
               payload_template: "{{previous_state}} -> {{evidence_state}}"
             })

    assert {:ok, %{"transition_count" => 1, "patterns" => [flipped]}} =
             PatternDiscovery.run(%{},
               feature_source: source(matrix()),
               scanner: opposite_scanner()
             )

    assert flipped["current_evidence"]["direction"] == "negative"

    assert [job] =
             all_enqueued(worker: Mcp.Triggers.FireJob)
             |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))

    assert job.args["payload"]["lifecycle_event"] == "direction_flipped"
    assert job.args["payload"]["previous_state"] == "recurring"
    assert job.args["payload"]["evidence_state"] == "recurring"
  end

  defp scanner(state \\ "recurring") do
    fn _matrix, _opts ->
      %{
        "algorithm_version" => "patterns-v2",
        "evidence_model_version" => 2,
        "readiness" => %{
          "status" => "ready",
          "day_count" => 365,
          "training_days" => 274,
          "holdout_days" => 91,
          "declared_hypotheses" => 1,
          "eligible_hypotheses" => 1
        },
        "feature_coverage" => %{
          "test.factor" => %{
            "observed_days" => 365,
            "coverage_ratio" => 1.0,
            "latest_observed_date" => "2025-12-31",
            "sources" => ["test.factor"]
          }
        },
        "rejection_funnel" => %{
          "eligibility" => %{"eligible" => 1},
          "training" => %{"training_passed" => 1},
          "holdout" => %{"holdout_passed" => 1}
        },
        "warnings" => [],
        "candidates" => [Map.put(candidate(), "evidence_state", state)],
        "evaluations" => [evaluation()]
      }
    end
  end

  defp scanner_with_coverage(coverage) do
    result = scanner().(nil, []) |> Map.put("feature_coverage", coverage)
    fn _matrix, _opts -> result end
  end

  defp not_ready_scanner do
    fn _matrix, _opts ->
      %{
        "algorithm_version" => "patterns-v2",
        "evidence_model_version" => 2,
        "readiness" => %{"status" => "not_ready", "eligible_hypotheses" => 0},
        "feature_coverage" => %{},
        "rejection_funnel" => %{},
        "warnings" => [],
        "candidates" => [],
        "evaluations" => []
      }
    end
  end

  defp source_change_scanner do
    base = scanner().(nil, [])
    [candidate] = base["candidates"]
    [evaluation] = base["evaluations"]

    changed_candidate =
      candidate
      |> Map.put("fingerprint", "evidence-replacement")
      |> Map.put("factor_sources", ["replacement"])

    changed_evaluation =
      evaluation
      |> Map.put("decision", "not_evaluable")
      |> Map.put("reason", "factor_source_changed")
      |> Map.put("factor_sources", ["replacement"])

    fn _matrix, _opts ->
      base
      |> Map.put("candidates", [changed_candidate])
      |> Map.put("evaluations", [changed_evaluation])
    end
  end

  defp opposite_scanner do
    base = scanner().(nil, [])

    opposite_candidate =
      candidate()
      |> Map.put("fingerprint", "evidence-negative")
      |> Map.put("direction", "negative")

    opposite_evaluation =
      evaluation()
      |> Map.put("decision", "contradiction")
      |> Map.put("reason", "opposite_direction")
      |> Map.put("direction", "negative")

    fn _matrix, _opts ->
      base
      |> Map.put("candidates", [opposite_candidate])
      |> Map.put("evaluations", [opposite_evaluation])
    end
  end

  defp candidate do
    %{
      "fingerprint" => "evidence-1",
      "semantic_fingerprint" => "semantic-1",
      "factor" => "test.factor",
      "outcome" => "test.outcome",
      "lag_days" => 0,
      "direction" => "positive",
      "evidence_state" => "recurring",
      "n" => 365,
      "coverage" => 1.0,
      "spearman_r" => 0.5,
      "adjusted_spearman_r" => 0.4,
      "familywise_p" => 0.01,
      "factor_sources" => ["test.factor"],
      "outcome_sources" => ["test.outcome"],
      "from" => "2025-01-01",
      "to" => "2025-12-31",
      "summary" => "Factor was associated with outcome.",
      "groups" => nil
    }
  end

  defp evaluation do
    %{
      "semantic_fingerprint" => "semantic-1",
      "factor" => "test.factor",
      "outcome" => "test.outcome",
      "lag_days" => 0,
      "decision" => "hit",
      "reason" => "holdout_passed",
      "direction" => "positive",
      "n" => 365,
      "coverage" => 1.0,
      "factor_sources" => ["test.factor"],
      "outcome_sources" => ["test.outcome"]
    }
  end

  defp ledger_run(window_to) do
    %{
      "scan_kind" => "canonical",
      "authoritative" => true,
      "status" => "completed",
      "algorithm_version" => "patterns-v2",
      "evidence_model_version" => 2,
      "window_from" => Date.add(Date.from_iso8601!(window_to), -364) |> Date.to_iso8601(),
      "window_to" => window_to,
      "readiness" => %{"status" => "ready"},
      "rejection_funnel" => %{},
      "feature_coverage" => %{},
      "warnings" => []
    }
  end

  defp ledger_candidate(state, direction) do
    %{
      "fingerprint" => "semantic-1-#{direction}",
      "semantic_fingerprint" => "semantic-1",
      "pattern_type" => "lagged_association",
      "factor_key" => "test.factor",
      "outcome_key" => "test.outcome",
      "lag_days" => 0,
      "source_key" => "test.outcome",
      "window_from" => "2025-01-01",
      "window_to" => "2025-12-31",
      "evidence_state" => state,
      "evidence" => %{
        "direction" => direction,
        "n" => 365,
        "coverage" => 1.0,
        "factor_sources" => ["test.factor"],
        "outcome_sources" => ["test.outcome"]
      },
      "summary" => %{"direction" => direction, "n" => 365}
    }
  end

  defp source(matrix), do: fn _from, _to, _opts -> {:ok, matrix} end
  defp window, do: %{"from" => "2025-01-01", "to" => "2025-12-31"}

  defp matrix(overrides \\ %{}) do
    Map.merge(
      %{
        "version" => 2,
        "from" => "2025-01-01",
        "to" => "2025-12-31",
        "days" => List.duplicate(%{"date" => "2025-01-01", "features" => %{}}, 365),
        "definitions" => [],
        "sources_skipped" => [],
        "truncated" => []
      },
      overrides
    )
  end

  defp travel_matrix do
    to = Date.add(Mcp.Timeline.today_local(), -1)
    from = Date.add(to, -364)
    travel = innovations(365, 307) |> Enum.map(&if(&1 >= 0.0, do: 1.0, else: 0.0))
    noise = innovations(365, 401)

    days =
      Enum.zip(travel, noise)
      |> Enum.with_index()
      |> Enum.map(fn {{travel_day, jitter}, index} ->
        %{
          "date" => Date.add(from, index) |> Date.to_iso8601(),
          "features" => %{
            "location.travel_day" => %{
              "value" => travel_day,
              "source" => "environment.locations"
            },
            "test.outcome" => %{
              "value" => (travel_day * 2.0 - 1.0) * 10.0 + jitter * 0.01,
              "source" => "test.outcome"
            }
          }
        }
      end)

    %{
      "version" => 2,
      "from" => Date.to_iso8601(from),
      "to" => Date.to_iso8601(to),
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

  defp innovations(count, seed) do
    1..count
    |> Enum.map_reduce(seed, fn _index, state ->
      next = rem(state * 1_103_515_245 + 12_345, 2_147_483_648)
      {next / 1_073_741_824 - 1.0, next}
    end)
    |> elem(0)
  end

  defp restore_trigger_emits(nil), do: Application.delete_env(:mcp, :trigger_emits)
  defp restore_trigger_emits(value), do: Application.put_env(:mcp, :trigger_emits, value)
end
