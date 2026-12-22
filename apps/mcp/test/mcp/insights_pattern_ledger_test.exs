defmodule Mcp.Insights.PatternLedgerTest do
  use ExUnit.Case, async: false

  alias Mcp.Insights.{PatternLedger, Patterns}

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Insights, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "novel diagnostic evidence never creates or updates a canonical card" do
    assert {:ok, result} =
             PatternLedger.record(
               run("2026-03-31", "diagnostic", false),
               [candidate("recurring")],
               [evaluation("hit")]
             )

    assert result["candidates"] == []
    assert [%{"candidate_id" => nil, "candidate_authoritative" => false}] = result["evidence"]
    assert Patterns.list_candidates() == []
    assert Patterns.stats()["total"] == 0
  end

  test "v2 robust requires a non-overlapping 91-day forward confirmation" do
    assert {:ok, first} =
             PatternLedger.record(run("2026-03-31"), [candidate("recurring")], [evaluation("hit")])

    [card] = first["candidates"]
    assert card["evidence_state"] == "recurring"
    assert card["confirmation_count"] == 1

    assert {:ok, second} =
             PatternLedger.record(run("2026-05-01"), [candidate("recurring")], [evaluation("hit")])

    [card] = second["candidates"]
    assert card["evidence_state"] == "recurring"
    assert card["confirmation_count"] == 1

    assert {:ok, third} =
             PatternLedger.record(run("2026-06-30"), [candidate("recurring")], [evaluation("hit")])

    [card] = third["candidates"]
    assert card["evidence_state"] == "robust"
    assert card["confirmation_count"] == 2
    assert card["confirmed_through"] == "2026-06-30"
  end

  test "two explicit comparable misses use canonical window dates and retain positive evidence" do
    assert {:ok, seeded} =
             PatternLedger.record(run("2026-03-31"), [candidate("recurring")], [evaluation("hit")])

    [seed] = seeded["candidates"]
    positive_evidence_id = seed["canonical_evidence_id"]

    assert {:ok, first_miss} =
             PatternLedger.record(run("2026-04-10"), [], [evaluation("comparable_miss")])

    [card] = first_miss["candidates"]
    assert card["evidence_state"] == "recurring"
    assert card["comparable_miss_count"] == 1
    assert card["canonical_evidence_id"] == positive_evidence_id
    refute card["latest_evidence_id"] == positive_evidence_id

    assert {:ok, replay} =
             PatternLedger.record(run("2026-04-20"), [], [evaluation("comparable_miss")])

    assert [card] = replay["candidates"]
    assert card["comparable_miss_count"] == 1
    assert card["evidence_state"] == "recurring"

    assert {:ok, second_miss} =
             PatternLedger.record(run("2026-05-08"), [], [evaluation("comparable_miss")])

    assert [card] = second_miss["candidates"]
    assert card["comparable_miss_count"] == 2
    assert card["evidence_state"] == "weakened"
    assert card["canonical_evidence_id"] == positive_evidence_id
  end

  test "one contradiction remains pending and a second separated confirmation flips direction" do
    assert {:ok, seeded} =
             PatternLedger.record(run("2026-03-31"), [candidate("recurring")], [evaluation("hit")])

    [seed] = seeded["candidates"]

    opposite = candidate("recurring", "negative")
    contradiction = evaluation("contradiction", "negative")

    assert {:ok, first} = PatternLedger.record(run("2026-04-10"), [opposite], [contradiction])
    [card] = first["candidates"]
    assert card["evidence_state"] == "recurring"
    assert card["current_evidence"]["direction"] == "positive"
    assert card["pending_direction"] == "negative"
    assert card["contradiction_count"] == 1
    assert List.last(card["history"])["event"] == "pending_contradiction"

    assert {:ok, second} = PatternLedger.record(run("2026-05-08"), [opposite], [contradiction])
    [card] = second["candidates"]
    assert card["id"] == seed["id"]
    assert card["evidence_state"] == "recurring"
    assert card["current_evidence"]["direction"] == "negative"
    assert card["pending_direction"] == nil
    assert List.last(card["history"])["event"] == "direction_flipped"
    assert List.last(card["history"])["from_evidence_state"] == "recurring"
    assert List.last(card["history"])["to_evidence_state"] == "recurring"
  end

  test "an opposite-direction tentative result remains a pending contradiction" do
    assert {:ok, seeded} =
             PatternLedger.record(run("2026-03-31"), [candidate("recurring")], [evaluation("hit")])

    [seed] = seeded["candidates"]
    supporting_id = seed["canonical_evidence_id"]
    tentative_opposite = candidate("tentative", "negative")
    contradiction = evaluation("contradiction", "negative")

    assert {:ok, first} =
             PatternLedger.record(run("2026-04-10"), [tentative_opposite], [contradiction])

    assert [card] = first["candidates"]
    assert card["evidence_state"] == "recurring"
    assert card["canonical_evidence_id"] == supporting_id
    assert card["pending_direction"] == "negative"
    assert card["contradiction_count"] == 1
    assert List.last(card["history"])["event"] == "pending_contradiction"

    assert [%{"decision" => "contradiction", "candidate_authoritative" => true}] =
             first["evidence"]

    assert {:ok, repeated} =
             PatternLedger.record(run("2026-04-20"), [tentative_opposite], [contradiction])

    assert [card] = repeated["candidates"]
    assert card["pending_direction"] == "negative"
    assert card["contradiction_count"] == 1
    assert List.last(card["history"])["event"] == "pending_contradiction"
  end

  test "a training-only hit cannot replace the held-out evidence supporting a robust card" do
    assert {:ok, _first} =
             PatternLedger.record(
               run("2026-03-31"),
               [candidate("recurring")],
               [evaluation("hit")]
             )

    assert {:ok, confirmed} =
             PatternLedger.record(
               run("2026-06-30"),
               [candidate("recurring")],
               [evaluation("hit")]
             )

    [robust] = confirmed["candidates"]
    assert robust["evidence_state"] == "robust"
    supporting_id = robust["canonical_evidence_id"]
    last_confirmed = robust["last_seen"]

    assert {:ok, inconclusive} =
             PatternLedger.record(
               run("2026-10-01"),
               [candidate("tentative")],
               [evaluation("hit")]
             )

    [card] = inconclusive["candidates"]
    assert card["evidence_state"] == "robust"
    assert card["canonical_evidence_id"] == supporting_id
    assert card["last_seen"] == last_confirmed
    refute card["latest_evidence_id"] == supporting_id
    assert List.last(card["history"])["event"] == "training_only_inconclusive"
    assert [%{"candidate_authoritative" => false}] = inconclusive["evidence"]
  end

  test "an unambiguous legacy card is adopted in place with v2 identity and preference" do
    assert {:ok, %{"candidates" => [legacy]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "fingerprint" => "legacy-fingerprint",
                 "pattern_type" => "correlation",
                 "factor_key" => "test.factor",
                 "outcome_key" => "test.outcome",
                 "lag_days" => 0,
                 "source_key" => "legacy-source",
                 "evidence_state" => "robust"
               }
             ])

    assert {:ok, _dismissed} = Patterns.set_preference(legacy["id"], "dismissed")

    assert {:ok, adopted} =
             PatternLedger.record(run("2026-03-31"), [candidate("recurring")], [evaluation("hit")])

    [card] = adopted["candidates"]

    assert card["id"] == legacy["id"]
    assert card["owner_preference"] == "dismissed"
    assert card["semantic_fingerprint"] == "semantic-1"
    assert card["source_key"] == "test.outcome"
    assert card["evidence_model_version"] == 2
    assert length(Patterns.list_candidates()) == 1
  end

  test "Console paging rejects a stale cursor and keeps diagnostics out of canonical header" do
    for index <- 1..3 do
      semantic = "semantic-#{index}"

      assert {:ok, _} =
               PatternLedger.record(
                 run(Date.add(~D[2026-03-31], index) |> Date.to_iso8601()),
                 [candidate("recurring", "positive", semantic)],
                 [evaluation("hit", "positive", semantic)]
               )
    end

    first = Patterns.console_snapshot(limit: 2)
    assert length(first["patterns"]) == 2
    assert is_binary(first["next_cursor"])
    canonical_id = first["latest_run"]["id"]

    assert {:ok, _diagnostic} =
             PatternLedger.record(
               run("2026-08-01", "diagnostic", false),
               [candidate("recurring", "positive", "diagnostic-only")],
               [evaluation("hit", "positive", "diagnostic-only")]
             )

    assert Patterns.console_snapshot()["latest_run"]["id"] == canonical_id

    [card | _] = Patterns.list_candidates()
    assert {:ok, _} = Patterns.set_preference(card["id"], "following")

    stale = Patterns.console_snapshot(limit: 2, cursor: first["next_cursor"])
    assert stale["cursor_stale"]
    assert stale["patterns"] == []
    assert stale["next_cursor"] == nil
  end

  test "Console run diagnostics page immutable aggregate comparisons with an exact total" do
    evaluations =
      for index <- 1..27,
          do: evaluation("not_evaluable", "positive", "comparison-#{index}")

    assert {:ok, result} =
             PatternLedger.record(run("2026-03-31", "canonical", false), [], evaluations)

    run_id = result["run"]["id"]

    assert {:ok, _other_run} =
             PatternLedger.record(run("2026-04-01"), [], [evaluation("not_evaluable")])

    first = Patterns.run_diagnostics(run_id, limit: 1_000)
    assert first["run_id"] == run_id
    assert first["total"] == 27
    assert first["limit"] == 25
    assert first["offset"] == 0
    assert length(first["evidence"]) == 25

    second = Patterns.run_diagnostics(run_id, offset: 25)
    assert second["total"] == 27
    assert second["limit"] == 25
    assert second["offset"] == 25
    assert length(second["evidence"]) == 2
    assert first["evidence"] ++ second["evidence"] == result["evidence"]

    assert %{"evidence" => [], "total" => 27, "offset" => 50} =
             Patterns.run_diagnostics(run_id, offset: 50)

    assert %{"evidence" => [one], "limit" => 1} = Patterns.run_diagnostics(run_id, limit: 1)
    assert one == hd(result["evidence"])
    assert Patterns.list_candidates() == []
  end

  test "Console run diagnostics exclude diagnostic and legacy runs and validate offsets" do
    assert {:ok, diagnostic} =
             PatternLedger.record(run("2026-03-31", "diagnostic", false), [], [evaluation("hit")])

    assert Patterns.run_diagnostics(diagnostic["run"]["id"]) == {:error, :not_found}

    assert {:ok, legacy} = Patterns.upsert_scan_results(%{}, [])
    assert Patterns.run_diagnostics(legacy["run"]["id"]) == {:error, :not_found}

    assert Patterns.run_diagnostics(-1) == {:error, :not_found}
    assert {:ok, result} = PatternLedger.record(run("2026-04-01"), [], [])
    run_id = result["run"]["id"]
    assert %{"evidence" => [], "total" => 0} = Patterns.run_diagnostics(run_id)

    for offset <- [-1, "1", nil, 1.5] do
      assert_raise ArgumentError, "offset must be a nonnegative integer", fn ->
        Patterns.run_diagnostics(run_id, offset: offset)
      end
    end
  end

  test "stored evidence retains readiness counts for rejected and selected comparisons" do
    thresholds = %{"paired_days" => 92, "observed_months" => 9}

    readiness = %{
      "status" => "insufficient_history",
      "thresholds" => thresholds
    }

    rejected_readiness = %{
      "paired_days" => 74,
      "observed_months" => 5,
      "training_days" => 50,
      "holdout_days" => 24,
      "blockers" => ["insufficient_overlap", "insufficient_months"]
    }

    selected_readiness = %{
      "paired_days" => 365,
      "observed_months" => 12,
      "training_days" => 274,
      "holdout_days" => 91,
      "blockers" => []
    }

    rejected =
      evaluation("not_evaluable", "positive", "rejected")
      |> Map.put("readiness", rejected_readiness)

    selected = evaluation("hit") |> Map.put("readiness", selected_readiness)

    assert {:ok, result} =
             PatternLedger.record(
               run("2026-03-31", "canonical", false) |> Map.put("readiness", readiness),
               [candidate("recurring")],
               [rejected, selected]
             )

    run_id = result["run"]["id"]
    assert Patterns.get_run(run_id)["readiness"] == readiness
    assert [rejected_row, selected_row] = Patterns.run_diagnostics(run_id)["evidence"]
    assert rejected_row["evidence"]["readiness"] == rejected_readiness
    assert selected_row["evidence"]["evaluation"]["readiness"] == selected_readiness
    assert Patterns.list_candidates() == []
  end

  test "a 50-card Console snapshot batch-loads ledger evidence and runs" do
    candidates =
      for index <- 1..50,
          do: candidate("recurring", "positive", "batch-semantic-#{index}")

    evaluations =
      for index <- 1..50,
          do: evaluation("hit", "positive", "batch-semantic-#{index}")

    assert {:ok, _} = PatternLedger.record(run("2026-03-31"), candidates, evaluations)

    handler = "patterns-snapshot-#{System.unique_integer([:positive])}"
    parent = self()

    :ok =
      :telemetry.attach(
        handler,
        [:mcp, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:repo] == Mcp.Repos.Insights, do: send(parent, :insights_query)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    snapshot = Patterns.console_snapshot(limit: 50)
    assert length(snapshot["patterns"]) == 50

    query_count = drain_queries(0)
    assert query_count in 1..25
  end

  defp run(window_to, scan_kind \\ "canonical", authoritative \\ true) do
    %{
      "scan_kind" => scan_kind,
      "authoritative" => authoritative,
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

  defp candidate(state, direction \\ "positive", semantic \\ "semantic-1") do
    %{
      "fingerprint" => "#{semantic}-#{direction}",
      "semantic_fingerprint" => semantic,
      "pattern_type" => "lagged_association",
      "factor_key" => "test.factor",
      "outcome_key" => "test.outcome",
      "lag_days" => 0,
      "source_key" => "test.outcome",
      "window_from" => "2025-04-01",
      "window_to" => "2026-03-31",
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

  defp evaluation(decision, direction \\ "positive", semantic \\ "semantic-1") do
    %{
      "semantic_fingerprint" => semantic,
      "factor" => "test.factor",
      "outcome" => "test.outcome",
      "lag_days" => 0,
      "decision" => decision,
      "reason" => decision,
      "direction" => direction,
      "n" => 365,
      "coverage" => 1.0,
      "factor_sources" => ["test.factor"],
      "outcome_sources" => ["test.outcome"]
    }
  end

  defp drain_queries(count) do
    receive do
      :insights_query -> drain_queries(count + 1)
    after
      0 -> count
    end
  end
end
