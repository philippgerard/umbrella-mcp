defmodule Mcp.Insights.PatternsTest do
  use ExUnit.Case, async: false

  alias Mcp.Insights.Patterns

  setup do
    insights = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Insights, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(insights)
    end)

    :ok
  end

  test "upsert_scan_results persists a run and creates a new candidate with string-keyed maps" do
    assert {:ok, %{"run" => run, "candidates" => [candidate]}} =
             Patterns.upsert_scan_results(
               %{
                 "window_from" => "2026-06-01",
                 "window_to" => "2026-06-30",
                 "algorithm_version" => "test-v1",
                 "metadata" => %{"families" => ["sleep"]}
               },
               [
                 %{
                   "pattern_type" => "correlation",
                   "factor_key" => "music.late_scrobbles",
                   "outcome_key" => "health.sleep_minutes",
                   "lag_days" => 1,
                   "source_key" => "whoop",
                   "window_from" => "2026-06-01",
                   "window_to" => "2026-06-30",
                   "evidence_state" => "tentative",
                   "evidence" => %{"n" => 34, "pearson_r" => -0.42},
                   "summary" => %{"n" => 34, "direction" => "negative"}
                 }
               ]
             )

    assert run["status"] == "completed"
    assert run["candidate_count"] == 1
    assert run["metadata"] == %{"families" => ["sleep"]}

    assert is_integer(candidate["id"])
    assert is_binary(candidate["fingerprint"])
    assert candidate["evidence_state"] == "tentative"
    assert candidate["owner_preference"] == "new"
    assert candidate["current_evidence"] == %{"n" => 34, "pearson_r" => -0.42}
    assert candidate["current_summary"] == %{"n" => 34, "direction" => "negative"}
    assert candidate["prior_summary"] == nil
    assert [%{"event" => "first_seen"}] = candidate["history"]

    assert Patterns.get_candidate(candidate["fingerprint"]) == candidate
    assert [^candidate] = Patterns.list_candidates(limit: 5)
  end

  test "scan upserts keep owner preference separate and record evidence transitions" do
    assert {:ok, %{"candidates" => [initial]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "pattern_type" => "binary_exposure",
                 "factor_key" => "location.away_day",
                 "outcome_key" => "mood.energy",
                 "lag_days" => 0,
                 "evidence_state" => "tentative",
                 "summary" => %{"delta" => -0.8, "n" => 40}
               }
             ])

    assert {:ok, followed} = Patterns.set_preference(initial["fingerprint"], "following")
    assert followed["owner_preference"] == "following"
    assert followed["evidence_state"] == "tentative"

    assert {:ok, %{"candidates" => [updated]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "pattern_type" => "binary_exposure",
                 "factor_key" => "location.away_day",
                 "outcome_key" => "mood.energy",
                 "lag_days" => 0,
                 "evidence_state" => "robust",
                 "summary" => %{"delta" => -1.1, "n" => 82}
               }
             ])

    assert updated["id"] == initial["id"]
    assert updated["fingerprint"] == initial["fingerprint"]
    assert updated["owner_preference"] == "following"
    assert updated["evidence_state"] == "robust"
    assert updated["prior_summary"] == %{"delta" => -0.8, "n" => 40}
    assert updated["current_summary"] == %{"delta" => -1.1, "n" => 82}
    assert updated["first_seen"] == initial["first_seen"]
    assert updated["last_seen"] >= initial["last_seen"]
    assert updated["last_changed"] >= initial["last_changed"]
    assert Enum.map(updated["history"], & &1["event"]) == ["first_seen", "changed"]
  end

  test "list filters and preference updates support dismissed candidates" do
    assert {:ok, %{"candidates" => [candidate]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "fingerprint" => "manual-fingerprint",
                 "pattern_type" => "correlation",
                 "factor_key" => "weather.pm2_5",
                 "outcome_key" => "health.symptom.headache",
                 "evidence_state" => "recurring"
               }
             ])

    assert {:ok, dismissed} = Patterns.set_preference(candidate["id"], "dismissed")
    assert dismissed["owner_preference"] == "dismissed"

    assert [dismissed_by_filter] = Patterns.list_candidates(owner_preference: "dismissed")
    assert dismissed_by_filter["fingerprint"] == "manual-fingerprint"
    assert [] = Patterns.list_candidates(include_dismissed: false)

    assert {:ok, notified} = Patterns.mark_notified("manual-fingerprint")
    assert is_integer(notified["last_notified"])
  end

  test "complete successful scans weaken previously active unseen candidates without changing preference" do
    assert {:ok, %{"candidates" => [kept, missing], "weakened" => []}} =
             Patterns.upsert_scan_results(%{"complete_scan" => true}, [
               %{
                 "fingerprint" => "kept",
                 "pattern_type" => "correlation",
                 "factor_key" => "music.count",
                 "outcome_key" => "mood.valence",
                 "evidence_state" => "robust",
                 "summary" => %{"n" => 90}
               },
               %{
                 "fingerprint" => "missing",
                 "pattern_type" => "correlation",
                 "factor_key" => "weather.rain",
                 "outcome_key" => "mood.energy",
                 "evidence_state" => "recurring",
                 "summary" => %{"n" => 45}
               }
             ])

    assert {:ok, followed} = Patterns.set_preference(missing["fingerprint"], "following")
    assert followed["owner_preference"] == "following"

    assert {:ok, %{"candidates" => [updated_kept], "weakened" => [weakened]}} =
             Patterns.upsert_scan_results(%{"complete_scan" => true}, [
               %{
                 "fingerprint" => "kept",
                 "pattern_type" => "correlation",
                 "factor_key" => "music.count",
                 "outcome_key" => "mood.valence",
                 "evidence_state" => "robust",
                 "summary" => %{"n" => 95}
               }
             ])

    assert updated_kept["id"] == kept["id"]
    assert weakened["id"] == missing["id"]
    assert weakened["evidence_state"] == "weakened"
    assert weakened["owner_preference"] == "following"
    assert weakened["last_seen"] == missing["last_seen"]
    assert weakened["prior_summary"] == %{"n" => 45}
    assert weakened["current_summary"] == %{"evidence_state" => "weakened", "n" => 45}
    assert Enum.map(weakened["history"], & &1["event"]) == ["first_seen", "weakened_unseen"]
  end

  test "partial or failed complete scans do not weaken unseen candidates" do
    assert {:ok, %{"candidates" => [active]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "fingerprint" => "active",
                 "pattern_type" => "correlation",
                 "factor_key" => "music.count",
                 "outcome_key" => "mood.valence",
                 "evidence_state" => "recurring"
               }
             ])

    assert {:ok, %{"weakened" => []}} =
             Patterns.upsert_scan_results(%{"complete_scan" => true, "status" => "partial"}, [])

    assert Patterns.get_candidate("active")["evidence_state"] == "recurring"

    assert {:ok, %{"weakened" => []}} =
             Patterns.upsert_scan_results(%{"complete_scan" => true, "status" => "failed"}, [])

    assert Patterns.get_candidate("active")["evidence_state"] == active["evidence_state"]
  end

  test "stats returns console counts by evidence state and owner preference" do
    assert {:ok, %{"candidates" => [new_candidate, followed_candidate, dismissed_candidate]}} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "fingerprint" => "new",
                 "pattern_type" => "correlation",
                 "factor_key" => "music.count",
                 "outcome_key" => "mood.valence",
                 "evidence_state" => "tentative"
               },
               %{
                 "fingerprint" => "followed",
                 "pattern_type" => "correlation",
                 "factor_key" => "weather.rain",
                 "outcome_key" => "mood.energy",
                 "evidence_state" => "robust"
               },
               %{
                 "fingerprint" => "dismissed",
                 "pattern_type" => "correlation",
                 "factor_key" => "weather.pm2_5",
                 "outcome_key" => "health.symptom.headache",
                 "evidence_state" => "weakened"
               }
             ])

    assert {:ok, _} = Patterns.set_preference(followed_candidate["id"], "following")
    assert {:ok, _} = Patterns.set_preference(dismissed_candidate["id"], "dismissed")
    assert new_candidate["owner_preference"] == "new"

    assert Patterns.stats() == %{
             "total" => 3,
             "active" => 2,
             "new" => 1,
             "dismissed" => 1,
             "by_evidence_state" => %{
               "tentative" => 1,
               "recurring" => 0,
               "robust" => 1,
               "weakened" => 1
             },
             "by_owner_preference" => %{
               "new" => 1,
               "following" => 1,
               "dismissed" => 1
             }
           }
  end

  test "validates candidate identity and states" do
    assert {:error, msg} = Patterns.upsert_scan_results(%{"status" => "stale"}, [])
    assert msg =~ "unknown status"

    assert {:error, "pattern_type is required"} =
             Patterns.upsert_scan_results(%{}, [
               %{"factor_key" => "music.count", "outcome_key" => "mood.valence"}
             ])

    assert {:error, msg} =
             Patterns.upsert_scan_results(%{}, [
               %{
                 "pattern_type" => "correlation",
                 "factor_key" => "music.count",
                 "outcome_key" => "mood.valence",
                 "evidence_state" => "certain"
               }
             ])

    assert msg =~ "unknown evidence_state"

    assert {:error, msg} = Patterns.set_preference("missing", "archived")
    assert msg =~ "unknown owner_preference"
  end
end
