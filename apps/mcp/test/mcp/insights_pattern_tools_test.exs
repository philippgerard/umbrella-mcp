defmodule Mcp.Insights.PatternToolsTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import Mcp.ToolHelpers

  alias Mcp.Insights.Patterns
  alias Mcp.Tools

  setup do
    owners =
      for repo <- [Mcp.Repos.Insights, Mcp.Repos.Oban, Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_source = Application.get_env(:mcp, :insights_feature_source)
    previous_scanner = Application.get_env(:mcp, :insights_pattern_scanner)
    Application.put_env(:mcp, :insights_feature_source, source(empty_matrix()))
    Application.put_env(:mcp, :insights_pattern_scanner, scanner())

    on_exit(fn ->
      restore(:insights_feature_source, previous_source)
      restore(:insights_pattern_scanner, previous_scanner)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "discover queues a receipt and bounded read tools explain the terminal ledger" do
    assert {:ok, %{"accepted" => true, "scan_id" => scan_id, "scan_kind" => "canonical"}} =
             call_tool(Tools.InsightsDiscoverPatterns, %{})

    request = Patterns.get_scan(scan_id)
    assert is_integer(request["oban_job_id"])

    assert {:ok, %{"state" => "queued"}} =
             call_tool(Tools.InsightsGetPatternScan, %{scan_id: scan_id})

    assert :ok =
             Mcp.Insights.DiscoveryWorker.perform(%Oban.Job{
               id: request["oban_job_id"],
               args: %{"request_id" => request["id"]},
               attempt: 1,
               max_attempts: 3
             })

    assert {:ok, %{"state" => "completed", "terminal_run_id" => run_id}} =
             call_tool(Tools.InsightsGetPatternScan, %{scan_id: scan_id})

    assert {:ok, %{"count" => 1, "patterns" => [listed]}} =
             call_tool(Tools.InsightsListPatterns, %{})

    assert listed["evidence_state"] == "recurring"
    assert {:ok, fetched} = call_tool(Tools.InsightsGetPattern, %{id: listed["id"]})
    assert fetched["fingerprint"] == listed["fingerprint"]

    assert {:ok, %{"count" => 1, "runs" => [%{"id" => ^run_id}]}} =
             call_tool(Tools.InsightsListPatternRuns, %{scan_kind: "canonical"})

    assert {:ok, %{"id" => ^run_id, "authoritative" => true, "evidence" => evidence}} =
             call_tool(Tools.InsightsGetPatternRun, %{id: run_id})

    assert [%{"decision" => "hit", "candidate_authoritative" => true}] = evidence
  end

  test "custom windows queue isolated diagnostic evidence" do
    assert {:ok, %{"scan_id" => scan_id, "scan_kind" => "diagnostic"}} =
             call_tool(Tools.InsightsDiscoverPatterns, %{
               from: "2026-01-01",
               to: "2026-03-21"
             })

    request = Patterns.get_scan(scan_id)

    assert :ok =
             Mcp.Insights.DiscoveryWorker.perform(%Oban.Job{
               id: request["oban_job_id"],
               args: %{"request_id" => request["id"]},
               attempt: 1,
               max_attempts: 3
             })

    assert Patterns.list_candidates() == []
    assert [run] = Patterns.list_runs(scan_kind: "diagnostic")
    assert run["authoritative"] == false
    assert [%{"candidate_id" => nil}] = Patterns.list_run_evidence(run["id"])
  end

  test "discover validates dates before enqueue and run reads report unknown ids" do
    assert {:error, message} =
             call_tool(Tools.InsightsDiscoverPatterns, %{from: "bad-date", to: "2026-03-21"})

    assert message =~ "from must be YYYY-MM-DD"
    assert Patterns.get_scan(1) == nil

    assert {:error, "pattern candidate not found"} =
             call_tool(Tools.InsightsGetPattern, %{id: 999_999})

    assert {:error, "pattern run not found"} =
             call_tool(Tools.InsightsGetPatternRun, %{id: 999_999})
  end

  test "discover rejects invalid biometric source pins before creating a receipt" do
    for invalid_source <- ["unsafe/source", "WHOOP", String.duplicate("x", 65_536)] do
      assert {:error, message} =
               call_tool(Tools.InsightsDiscoverPatterns, %{
                 from: "2026-01-01",
                 to: "2026-03-21",
                 source: invalid_source
               })

      assert message =~ "1..80-byte lower-case slug"
      refute message =~ invalid_source
    end

    assert %{rows: [[0]]} =
             Mcp.Repos.Insights.query!("SELECT COUNT(*) FROM pattern_scan_requests", [])

    assert %{rows: [[0]]} = Mcp.Repos.Oban.query!("SELECT COUNT(*) FROM oban_jobs", [])
  end

  test "discover authority and annotations declare a queued local mutation" do
    assert Tools.InsightsDiscoverPatterns.scopes() == ["insights:write"]

    assert Tools.InsightsDiscoverPatterns.annotations() == %{
             "readOnlyHint" => false,
             "destructiveHint" => false,
             "idempotentHint" => false
           }

    for tool <- [
          Tools.InsightsGetPatternScan,
          Tools.InsightsListPatternRuns,
          Tools.InsightsGetPatternRun
        ] do
      assert tool.scopes() == ["insights:read"]
      assert tool.annotations()["readOnlyHint"]
    end
  end

  test "scheduled worker creates a durable canonical receipt" do
    assert :ok = Mcp.Insights.DiscoveryWorker.perform(%Oban.Job{args: %{}})
    assert %{"scan_kind" => "canonical", "state" => "queued"} = Patterns.get_scan(1)
  end

  defp scanner do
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
        "feature_coverage" => %{},
        "rejection_funnel" => %{
          "eligibility" => %{"eligible" => 1},
          "training" => %{"training_passed" => 1},
          "holdout" => %{"holdout_passed" => 1}
        },
        "warnings" => [],
        "candidates" => [raw_candidate()],
        "evaluations" => [evaluation()]
      }
    end
  end

  defp raw_candidate do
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

  defp source(matrix), do: fn _from, _to, _opts -> {:ok, matrix} end

  defp empty_matrix do
    %{
      "version" => 2,
      "from" => "2025-01-01",
      "to" => "2025-12-31",
      "days" => [],
      "definitions" => [],
      "sources_skipped" => [],
      "truncated" => []
    }
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, value), do: Application.put_env(:mcp, key, value)
end
