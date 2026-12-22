defmodule McpWeb.Console.PatternsLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Insights.{Patterns, ScanRequests}

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pids =
      for repo <- [Mcp.Repos.Insights, Mcp.Repos.Approvals, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "distinguishes never-run from a completed empty discovery", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, "#patterns-latest-discovery")
    assert has_element?(view, "#patterns-no-run", "No discovery has completed yet")
    assert has_element?(view, "#patterns-empty-never-run", "zero candidates is not being treated")
    refute has_element?(view, "#patterns-axes")

    assert {:ok, _result} = Patterns.record_scan_results(v2_run(), [], [])
    send(view.pid, {:patterns_updated, 1})

    assert has_element?(view, "#patterns-empty-completed", "completed window produced zero")
    refute has_element?(view, "#patterns-no-run")
  end

  test "renders the snapshot-shaped canonical truth card and semantic v2 detail", %{conn: conn} do
    assert {:ok, %{"candidates" => [candidate]}} =
             Patterns.record_scan_results(
               v2_run(),
               [v2_candidate(1)],
               [evaluation(1)]
             )

    snapshot =
      Patterns.console_snapshot(
        owner_preference: "new",
        include_dismissed: false,
        sort: "strongest"
      )

    assert get_in(snapshot, ["patterns", Access.at(0), "canonical_evidence", "evidence", "n"]) ==
             120

    assert get_in(snapshot, ["patterns", Access.at(0), "latest_evidence", "decision"]) == "hit"

    {:ok, view, html} = live(conn, "/patterns")

    assert has_element?(
             view,
             "#patterns-latest-discovery .tc-pattern-run-status",
             "SCAN COMPLETED"
           )

    assert html =~ "2 sources supplied data · 1 did not"
    assert html =~ "8 of 12 comparisons eligible"
    refute html =~ "source-day median"
    refute has_element?(view, "#patterns-source-history")
    html = view |> element("#patterns-run-toggle") |> render_click()
    assert html =~ "patterns-v2"
    assert has_element?(view, "#patterns-run-detail", "70% source-day median")
    assert html =~ "calendar unavailable (skipped)"
    assert has_element?(view, "#patterns-axes[aria-label='Evidence and review summaries']")
    assert has_element?(view, "#patterns-count-active[data-count='1']", "active")
    assert has_element?(view, "#patterns-count-replicated[data-count='1']", "replicated")
    assert has_element?(view, "#patterns-count-not-seen[data-count='0']", "not seen")

    assert has_element?(
             view,
             "#patterns-count-reconciliation",
             "1 stored = 1 active + 0 not seen"
           )

    assert has_element?(view, "#patterns-count-reconciliation", "observational, not causal")
    assert has_element?(view, "#patterns-ledger[role='list']")
    assert has_element?(view, "#pattern-card-#{candidate["id"]}[role='listitem']")

    assert has_element?(
             view,
             "#pattern-select-#{candidate["id"]}[aria-expanded='true'][aria-current='true']"
           )

    assert has_element?(view, "#patterns-detail", "Observational association — not causal")
    assert html =~ "Late caffeine associated with shorter sleep"
    assert html =~ "caffeine after 18:00"
    assert html =~ "sleep duration"
    assert html =~ "120 paired days of 365 (33%)"
    assert html =~ "Training family-wise test passed"
    assert html =~ "Temporal holdout passed"
    assert html =~ "Adjusted association direction"
    assert html =~ "family-wise p-value"
    refute html =~ "q-value"
    assert html =~ "latest evaluation"
    assert html =~ "confirmed hit"

    assert has_element?(
             view,
             "#pattern-new-#{candidate["id"]}[aria-pressed='true']:not([disabled])"
           )

    refute html =~ "raw track"
    refute html =~ "private note"
    refute html =~ "52.5200"
  end

  test "completed non-authoritative canonical runs never claim authority or diagnostic isolation",
       %{
         conn: conn
       } do
    run =
      v2_run()
      |> Map.put("authoritative", false)
      |> Map.put("readiness", %{"status" => "limited"})

    assert {:ok, _result} = Patterns.record_scan_results(run, [], [])
    {:ok, view, html} = live(conn, "/patterns")

    assert has_element?(
             view,
             "#patterns-latest-discovery .tc-pattern-run-status",
             "COMPLETED · EVIDENCE UNCHANGED"
           )

    assert html =~ "Your existing patterns are unchanged"
    refute html =~ "completed run is diagnostic"
  end

  test "explains zero eligible comparisons with first-failure counts and useful next steps", %{
    conn: conn
  } do
    run =
      v2_run()
      |> Map.put("authoritative", false)
      |> Map.put("readiness", %{
        "status" => "not_ready",
        "eligible_hypotheses" => 0,
        "declared_hypotheses" => 12
      })
      |> Map.put("rejection_funnel", %{
        "eligibility" => %{
          "insufficient_full_pairs" => 8,
          "insufficient_month_spread" => 4,
          "eligible" => 0
        }
      })

    assert {:ok, _} = Patterns.record_scan_results(run, [], [])
    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, ".tc-pattern-run-status", "NO COMPARISONS ELIGIBLE")
    assert has_element?(view, "#patterns-latest-discovery", "0 of 12 comparisons eligible")
    assert has_element?(view, "#patterns-run-notice", "Your existing patterns are unchanged")

    assert has_element?(
             view,
             "#patterns-readiness-blockers [data-reason='insufficient_full_pairs'][data-count='8']"
           )

    assert has_element?(
             view,
             "#patterns-readiness-blockers [data-reason='insufficient_month_spread'][data-count='4']"
           )

    assert has_element?(view, "#patterns-readiness-summary", "Each comparison is counted once")
    assert has_element?(view, "#patterns-readiness-next-step a[href='/data-sources']")
    assert has_element?(view, "#patterns-empty-completed", "could not test for patterns")
    refute has_element?(view, "#patterns-refresh.tc-btn-primary")
    refute has_element?(view, "#patterns-run-detail")
  end

  test "loads comparison diagnostics only on inspection and pages without losing rows on reopen",
       %{conn: conn} do
    owner = self()
    previous = Application.get_env(:mcp_web, :patterns_run_diagnostics_fetcher)

    Application.put_env(:mcp_web, :patterns_run_diagnostics_fetcher, fn id, opts ->
      send(owner, {:run_details_requested, id, opts[:offset]})
      Patterns.run_diagnostics(id, opts)
    end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mcp_web, :patterns_run_diagnostics_fetcher, previous),
        else: Application.delete_env(:mcp_web, :patterns_run_diagnostics_fetcher)
    end)

    run =
      v2_run()
      |> Map.put("authoritative", false)
      |> Map.update!(
        "readiness",
        &Map.merge(&1, %{
          "status" => "not_ready",
          "eligible_hypotheses" => 0,
          "declared_hypotheses" => 27,
          "thresholds" => %{
            "min_pairs" => 92,
            "min_coverage" => 0.25,
            "min_training_pairs" => 60,
            "min_holdout_pairs" => 24,
            "min_covered_months" => 9,
            "min_half_pairs" => 30,
            "min_pairs_per_month" => 5
          }
        })
      )

    evaluations =
      for index <- 1..27 do
        evaluation(index, decision: "not_evaluable")
        |> Map.merge(%{
          "reason" => "insufficient_month_spread",
          "readiness" => %{
            "n" => 100,
            "coverage" => 0.274,
            "training_n" => 70,
            "holdout_n" => 30,
            "covered_months" => 7,
            "first_half_n" => 40,
            "second_half_n" => 60
          }
        })
      end

    assert {:ok, %{"run" => stored}} = Patterns.record_scan_results(run, [], evaluations)
    {:ok, view, _html} = live(conn, "/patterns")
    refute_received {:run_details_requested, _, _}

    view |> element("#patterns-run-toggle") |> render_click()
    assert_received {:run_details_requested, _, 0}
    assert has_element?(view, "#patterns-run-page-count", "1–25 of 27")
    assert has_element?(view, "#patterns-run-previous[disabled]")
    assert has_element?(view, "#patterns-run-next:not([disabled])")
    assert has_element?(view, "#patterns-run-comparisons [data-check='covered_months'] td", "7")
    assert has_element?(view, "#patterns-run-comparisons [data-check='covered_months'] td", "9")
    assert has_element?(view, "#patterns-run-comparisons [data-check='training_n'] td", "70")
    assert has_element?(view, "#patterns-run-comparisons [data-check='training_n'] td", "60")
    refute has_element?(view, "#patterns-run-thresholds-missing")

    view |> element("#patterns-run-next") |> render_click()
    assert_received {:run_details_requested, _, 25}
    assert has_element?(view, "#patterns-run-page-count", "26–27 of 27")
    assert has_element?(view, "#patterns-run-next[disabled]")
    rows = Patterns.run_diagnostics(stored["id"], offset: 25)["evidence"]
    for row <- rows, do: assert(has_element?(view, "#pattern-run-comparison-#{row["id"]}"))

    view |> element("#patterns-run-toggle") |> render_click()
    refute has_element?(view, "#patterns-run-detail")
    view |> element("#patterns-run-toggle") |> render_click()
    assert_received {:run_details_requested, _, 25}
    for row <- rows, do: assert(has_element?(view, "#pattern-run-comparison-#{row["id"]}"))

    view |> element("#patterns-run-previous") |> render_click()
    assert has_element?(view, "#patterns-run-page-count", "1–25 of 27")

    assert {:ok, %{"run" => newer}} =
             Patterns.record_scan_results(v2_run(window_to: "2026-04-01"), [], [evaluation(28)])

    send(view.pid, {:patterns_updated, newer["id"]})
    assert has_element?(view, "#patterns-run-page-count", "1–1 of 1")
    for row <- rows, do: refute(has_element?(view, "#pattern-run-comparison-#{row["id"]}"))
  end

  test "historical diagnostics never substitute current requirements or invent missing counts", %{
    conn: conn
  } do
    assert {:ok, _} =
             Patterns.record_scan_results(v2_run(), [], [evaluation(1, decision: "not_evaluable")])

    {:ok, view, _html} = live(conn, "/patterns")
    view |> element("#patterns-run-toggle") |> render_click()
    assert has_element?(view, "#patterns-run-thresholds-missing")
    assert has_element?(view, "#patterns-run-comparisons [data-check='n'] td", "120")
    assert has_element?(view, "#patterns-run-comparisons [data-check='n'] td", "Not recorded")

    assert has_element?(
             view,
             "#patterns-run-comparisons [data-check='covered_months'] td",
             "Not recorded"
           )

    refute has_element?(view, "#patterns-run-comparisons [data-check='n'] td", "92")
  end

  test "diagnostic read failures preserve the run summary and offer a read-only retry", %{
    conn: conn
  } do
    assert {:ok, _} = Patterns.record_scan_results(v2_run(), [], [evaluation(1)])
    previous = Application.get_env(:mcp_web, :patterns_run_diagnostics_fetcher)

    Application.put_env(:mcp_web, :patterns_run_diagnostics_fetcher, fn _, _ ->
      {:error, :unavailable}
    end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mcp_web, :patterns_run_diagnostics_fetcher, previous),
        else: Application.delete_env(:mcp_web, :patterns_run_diagnostics_fetcher)
    end)

    {:ok, view, _html} = live(conn, "/patterns")
    view |> element("#patterns-run-toggle") |> render_click()
    assert has_element?(view, "#patterns-run-diagnostics-error[role='alert']")
    assert has_element?(view, "#patterns-latest-discovery", "8 of 12 comparisons eligible")
    refute has_element?(view, "#patterns-load-error")
    Application.put_env(:mcp_web, :patterns_run_diagnostics_fetcher, &Patterns.run_diagnostics/2)
    view |> element("#patterns-run-diagnostics-retry") |> render_click()
    refute has_element?(view, "#patterns-run-diagnostics-error")
    assert has_element?(view, "#patterns-run-page-count", "1–1 of 1")
  end

  test "failed scans do not present missing readiness as a history problem", %{conn: conn} do
    run =
      v2_run()
      |> Map.put("status", "failed")
      |> Map.put("authoritative", false)
      |> Map.put("readiness", %{"status" => "not_ready"})

    assert {:ok, _} = Patterns.record_scan_results(run, [], [])
    {:ok, view, _html} = live(conn, "/patterns")
    assert has_element?(view, ".tc-pattern-run-status", "FAILED")
    assert has_element?(view, "#patterns-empty-no-evidence", "No candidate evidence is available")
    assert has_element?(view, "#patterns-refresh.tc-btn-primary")
    refute has_element?(view, ".tc-pattern-run-status", "NO COMPARISONS ELIGIBLE")
    refute has_element?(view, "#patterns-readiness-summary")
  end

  test "partial scans caveat skipped sources before any history guidance", %{conn: conn} do
    run =
      v2_run()
      |> Map.put("status", "partial")
      |> Map.put("authoritative", false)
      |> Map.put("readiness", %{
        "status" => "not_ready",
        "eligible_hypotheses" => 0,
        "declared_hypotheses" => 12
      })
      |> Map.put("rejection_funnel", %{
        "eligibility" => %{"insufficient_full_pairs" => 5, "eligible" => 0}
      })

    assert {:ok, _} = Patterns.record_scan_results(run, [], [])
    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, ".tc-pattern-run-status", "PARTIAL")
    refute has_element?(view, ".tc-pattern-run-status", "NO COMPARISONS ELIGIBLE")

    assert has_element?(
             view,
             "#patterns-readiness-blockers [data-reason='insufficient_full_pairs'][data-count='5']"
           )

    assert has_element?(view, "#patterns-readiness-incomplete", "calendar")

    assert has_element?(
             view,
             "#patterns-readiness-incomplete",
             "do not establish missing history"
           )

    assert has_element?(view, "#patterns-readiness-incomplete", "Restore unavailable sources")

    assert has_element?(
             view,
             "#patterns-readiness-summary > #patterns-readiness-incomplete + #patterns-readiness-blockers"
           )

    assert has_element?(view, "#patterns-empty-no-evidence", "could not establish authoritative")
  end

  test "completed scans omit the incomplete-scan caveat", %{conn: conn} do
    run =
      v2_run()
      |> Map.put("authoritative", false)
      |> Map.put("readiness", %{"status" => "not_ready"})
      |> Map.put("rejection_funnel", %{"eligibility" => %{"insufficient_full_pairs" => 3}})

    assert {:ok, _} = Patterns.record_scan_results(run, [], [])
    {:ok, view, _html} = live(conn, "/patterns")
    assert has_element?(view, "#patterns-readiness-summary")
    refute has_element?(view, "#patterns-readiness-incomplete")
  end

  test "distinguishes zero recorded stage counts from unavailable diagnostics", %{conn: conn} do
    run = v2_run() |> Map.put("rejection_funnel", %{"training" => %{"training_passed" => 0}})
    assert {:ok, _} = Patterns.record_scan_results(run, [], [])
    {:ok, view, _html} = live(conn, "/patterns")
    view |> element("#patterns-run-toggle") |> render_click()

    assert has_element?(
             view,
             "#patterns-run-funnel [aria-label='Discovery']",
             "No comparisons reached this stage"
           )

    assert has_element?(
             view,
             "#patterns-run-funnel [aria-label='Eligibility']",
             "No counts recorded"
           )
  end

  test "reconciles run, stored, active, replicated, not-seen, and review counts", %{conn: conn} do
    assert {:ok, _result} =
             Patterns.record_scan_results(v2_run(), [v2_candidate(1)], [evaluation(1)])

    weakened = Map.put(legacy_candidate(2), "evidence_state", "weakened")
    assert {:ok, %{"candidates" => [weakened]}} = Patterns.upsert_scan_results(%{}, [weakened])
    assert {:ok, _row} = Patterns.set_preference(weakened["id"], "dismissed")

    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, "#patterns-latest-discovery", "1 candidate observed in this run")
    assert has_element?(view, "#patterns-count-active[data-count='1']")
    assert has_element?(view, "#patterns-count-replicated[data-count='1']")
    assert has_element?(view, "#patterns-count-not-seen[data-count='1']")

    assert has_element?(
             view,
             "#patterns-count-reconciliation",
             "2 stored = 1 active + 1 not seen"
           )

    assert has_element?(view, "#patterns-count-reconciliation", "same 2 stored records")
    assert has_element?(view, "#patterns-count-needs-review[data-count='1']")
    assert has_element?(view, "#patterns-count-dismissed[data-count='1']")
  end

  test "legacy rows remain reviewable but are not presented as current-model proof", %{conn: conn} do
    assert {:ok, %{"candidates" => [candidate]}} =
             Patterns.upsert_scan_results(%{}, [legacy_candidate(1)])

    {:ok, view, html} = live(conn, "/patterns")

    assert has_element?(view, "#patterns-no-run", "No canonical v2 discovery has completed")
    assert has_element?(view, "#pattern-card-#{candidate["id"]}", "legacy · unverified")
    assert html =~ "Legacy evidence · not verified by the current model"
    assert html =~ "Legacy qualification checks are intentionally not projected"
    assert html =~ "legacy q-value"
    refute html =~ "Training family-wise test passed"
    assert has_element?(view, "#pattern-follow-#{candidate["id"]}")
  end

  test "review choices are optimistic, undoable, and stale-safe without changing evidence", %{
    conn: conn
  } do
    assert {:ok, %{"candidates" => [candidate]}} =
             Patterns.record_scan_results(v2_run(), [v2_candidate(1)], [evaluation(1)])

    evidence = candidate["current_evidence"]
    {:ok, view, _html} = live(conn, "/patterns")

    view
    |> element("#pattern-follow-#{candidate["id"]}")
    |> render_click()

    followed = Patterns.get_candidate(candidate["id"])
    assert followed["owner_preference"] == "following"
    assert followed["current_evidence"] == evidence

    assert has_element?(
             view,
             "#patterns-undo[aria-label='Undo review change for Late caffeine associated with shorter sleep']"
           )

    assert has_element?(
             view,
             "#patterns-feedback[role='status']",
             "Late caffeine associated with shorter sleep changed from needs review to following"
           )

    refute has_element?(view, "#pattern-card-#{candidate["id"]}")

    view |> element("#patterns-undo") |> render_click()

    restored = Patterns.get_candidate(candidate["id"])
    assert restored["owner_preference"] == "new"
    assert restored["current_evidence"] == evidence
    assert has_element?(view, "#pattern-card-#{candidate["id"]}")

    assert {:ok, external} =
             Patterns.set_preference(candidate["id"], "following",
               expected_updated_at: restored["updated_at"]
             )

    view
    |> element("#pattern-dismiss-#{candidate["id"]}")
    |> render_click()

    assert has_element?(view, "#patterns-feedback[role='alert']", "changed elsewhere")
    assert Patterns.get_candidate(candidate["id"])["updated_at"] == external["updated_at"]
    assert Patterns.get_candidate(candidate["id"])["owner_preference"] == "following"
    assert Patterns.get_candidate(candidate["id"])["current_evidence"] == evidence
  end

  test "review filtering is mutually exclusive and preserves server sort values", %{
    conn: conn
  } do
    candidates = [
      v2_candidate(1, state: "recurring", coverage: 0.45),
      v2_candidate(2, state: "tentative", coverage: 0.30)
    ]

    assert {:ok, %{"candidates" => projected}} =
             Patterns.record_scan_results(v2_run(), candidates, [evaluation(1), evaluation(2)])

    dismissed = Enum.find(projected, &(&1["factor_key"] == "routine.factor_2"))
    kept = Enum.find(projected, &(&1["factor_key"] == "routine.factor_1"))
    assert {:ok, _row} = Patterns.set_preference(dismissed["id"], "dismissed")

    {:ok, view, _html} = live(conn, "/patterns")
    assert has_element?(view, "#pattern-card-#{kept["id"]}")
    refute has_element?(view, "#pattern-card-#{dismissed["id"]}")

    view
    |> form("#patterns-filter",
      patterns_filter: %{
        "review" => "dismissed",
        "evidence" => "all",
        "sort" => "strongest"
      }
    )
    |> render_change()

    assert has_element?(view, "#patterns_filter_review option[value='dismissed'][selected]")
    refute has_element?(view, "#patterns_filter input[type='checkbox']")

    assert has_element?(
             view,
             "#pattern-card-#{dismissed["id"]}[data-owner-preference='dismissed']"
           )

    refute has_element?(view, "#pattern-card-#{kept["id"]}")

    view
    |> form("#patterns-filter",
      patterns_filter: %{
        "review" => "all",
        "evidence" => "tentative",
        "sort" => "coverage"
      }
    )
    |> render_change()

    assert has_element?(view, "#patterns_filter_sort option[value='coverage'][selected]")
    assert has_element?(view, "#pattern-card-#{dismissed["id"]}")
    refute has_element?(view, "#pattern-card-#{kept["id"]}")
  end

  test "selection exposes skip, focused detail, back, and truthful current-choice controls", %{
    conn: conn
  } do
    assert {:ok, %{"candidates" => candidates}} =
             Patterns.record_scan_results(
               v2_run(),
               [v2_candidate(1), v2_candidate(2)],
               [evaluation(1), evaluation(2)]
             )

    candidate_ids = MapSet.new(candidates, & &1["id"])

    [first, second] =
      Patterns.console_snapshot(
        owner_preference: "new",
        include_dismissed: false,
        sort: "strongest"
      )["patterns"]

    assert MapSet.new([first["id"], second["id"]]) == candidate_ids
    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(
             view,
             "#patterns-skip-detail[href='#patterns-detail-title-#{first["id"]}']"
           )

    view |> element("#pattern-select-#{second["id"]}") |> render_click()

    assert has_element?(view, "#pattern-card-#{second["id"]}.is-selected")

    assert has_element?(
             view,
             "#pattern-select-#{second["id"]}[aria-expanded='true'][aria-current='true']"
           )

    refute has_element?(view, "#pattern-card-#{first["id"]}.is-selected")

    assert has_element?(
             view,
             "#pattern-select-#{first["id"]}[aria-expanded='false']:not([aria-current])"
           )

    assert has_element?(
             view,
             "#patterns-detail[aria-labelledby='patterns-detail-title-#{second["id"]}']"
           )

    assert has_element?(
             view,
             "#patterns-detail-title-#{second["id"]}[tabindex='-1'][phx-mounted]"
           )

    assert has_element?(view, "#patterns-back-to-candidates")
    assert has_element?(view, "#pattern-new-#{second["id"]}[aria-pressed='true']:not([disabled])")

    assert has_element?(
             view,
             "#tc-navigation-toggle[aria-expanded='false'][aria-controls='tc-side']"
           )
  end

  test "labels the bounded evidence history and exposes its horizontal scroll region", %{
    conn: conn
  } do
    assert {:ok, _result} =
             Patterns.record_scan_results(
               v2_run(),
               [v2_candidate(1, history: evidence_history(6))],
               [evaluation(1)]
             )

    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, ".tc-pattern-history-head", "latest 5 of 6")

    assert has_element?(
             view,
             ".tc-pattern-history-scroll[role='region'][tabindex='0'][aria-label*='latest 5 of 6']"
           )

    assert has_element?(view, ".tc-pattern-history-scroll caption.sr-only")
    assert has_element?(view, ".tc-pattern-history-hint", "scroll horizontally")
  end

  test "ledger-read failure offers a real retry without queueing discovery or duplicate alerts",
       %{
         conn: conn
       } do
    gate = start_supervised!({Agent, fn -> 2 end})

    previous_fetcher = Application.get_env(:mcp_web, :patterns_snapshot_fetcher)

    Application.put_env(:mcp_web, :patterns_snapshot_fetcher, fn opts ->
      Agent.get_and_update(gate, fn
        remaining when remaining > 0 -> {{:error, :unavailable}, remaining - 1}
        0 -> {Patterns.console_snapshot(opts), 0}
      end)
    end)

    on_exit(fn ->
      if previous_fetcher do
        Application.put_env(:mcp_web, :patterns_snapshot_fetcher, previous_fetcher)
      else
        Application.delete_env(:mcp_web, :patterns_snapshot_fetcher)
      end
    end)

    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, "#patterns-load-error[role='alert']")
    assert has_element?(view, "#patterns-retry-load[phx-click='retry_load']", "retry ledger read")
    refute has_element?(view, "#patterns-refresh")
    refute has_element?(view, "#patterns-feedback[role='alert']")
    refute has_element?(view, ".tc-pattern-list-empty[role='alert']")

    view |> element("#patterns-retry-load") |> render_click()

    refute has_element?(view, "#patterns-load-error")
    assert has_element?(view, "#patterns-refresh[phx-click='refresh']")
    assert has_element?(view, "#patterns-feedback[role='status']", "Pattern evidence reloaded")
    refute_enqueued(worker: Mcp.Insights.DiscoveryWorker)
  end

  test "cursor paging restarts visibly if the candidate revision changes", %{conn: conn} do
    assert {:ok, %{"candidates" => candidates}} =
             Patterns.upsert_scan_results(%{}, Enum.map(1..51, &legacy_candidate/1))

    {:ok, view, html} = live(conn, "/patterns")
    assert row_count(html) == 50
    assert html =~ "showing 1–50 of 51 candidates"

    html = view |> element("#patterns-next-page") |> render_click()
    assert row_count(html) == 1
    assert html =~ "showing 51–51 of 51 candidates"

    html = view |> element("#patterns-previous-page") |> render_click()
    assert row_count(html) == 50

    candidate = List.first(candidates)
    assert {:ok, _row} = Patterns.set_preference(candidate["id"], "following")

    html = view |> element("#patterns-next-page") |> render_click()
    assert html =~ "ledger restarted at the first page"
    assert html =~ "showing 1–50 of 50 candidates"
    assert row_count(html) == 50
  end

  test "a first comparable miss is a caveat, not a weakened claim", %{conn: conn} do
    assert {:ok, _result} =
             Patterns.record_scan_results(v2_run(), [v2_candidate(1)], [evaluation(1)])

    assert {:ok, _result} =
             Patterns.record_scan_results(
               v2_run(window_to: "2026-04-10"),
               [],
               [evaluation(1, decision: "comparable_miss")]
             )

    snapshot = Patterns.console_snapshot(owner_preference: "new", include_dismissed: false)
    [pattern] = snapshot["patterns"]
    assert pattern["evidence_state"] == "recurring"
    assert pattern["canonical_evidence"]["decision"] == "hit"
    assert pattern["latest_evidence"]["decision"] == "comparable_miss"

    {:ok, view, html} = live(conn, "/patterns")
    assert has_element?(view, "#pattern-evaluation-caveat-#{pattern["id"]}")
    refute has_element?(view, "#pattern-evaluation-caveat-#{pattern["id"]}[role]")
    assert html =~ "comparable window did not reproduce"
    assert html =~ "1 miss is recorded"
    assert html =~ "retained positive evidence has not been weakened"
    assert has_element?(view, "#pattern-card-#{pattern["id"]}[data-evidence-state='recurring']")
    assert has_element?(view, "#pattern-card-#{pattern["id"]}", "replicated")
    refute html =~ "Not seen in the latest comparable discovery"
  end

  test "a training-only hit does not masquerade as a confirmed holdout hit", %{conn: conn} do
    assert {:ok, _result} =
             Patterns.record_scan_results(v2_run(), [v2_candidate(1)], [evaluation(1)])

    assert {:ok, _result} =
             Patterns.record_scan_results(
               v2_run(window_to: "2026-04-10"),
               [v2_candidate(1, state: "tentative")],
               [evaluation(1)]
             )

    snapshot = Patterns.console_snapshot(owner_preference: "new", include_dismissed: false)
    [pattern] = snapshot["patterns"]
    assert pattern["evidence_state"] == "recurring"

    assert get_in(pattern, ["canonical_evidence", "evidence", "holdout", "status"]) ==
             "holdout_passed"

    assert get_in(pattern, ["latest_evidence", "evidence", "holdout", "status"]) ==
             "holdout_effect_too_small"

    {:ok, view, html} = live(conn, "/patterns")
    assert has_element?(view, "#pattern-evaluation-caveat-#{pattern["id"]}")
    refute has_element?(view, "#pattern-evaluation-caveat-#{pattern["id"]}[role]")
    assert html =~ "training signal; holdout not confirmed"
    assert html =~ "stronger retained evidence was not replaced"
    refute html =~ "latest evaluation</span><span aria-hidden=\"true\"> · </span>confirmed hit"
  end

  test "refresh exposes durable queue state and a terminal failure without inventing evidence", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/patterns")

    html = view |> element("#patterns-refresh") |> render_click()
    assert html =~ "Discovery queued"
    assert html =~ "persisted evidence has not changed yet"
    assert_enqueued(worker: Mcp.Insights.DiscoveryWorker)

    scan = Patterns.console_snapshot()["scan"]
    raw = Patterns.get_scan(scan["scan_id"])
    assert {:ok, _failed} = ScanRequests.fail(raw["id"], "bounded provider failure")

    {:ok, failed_view, _html} = live(conn, "/patterns")

    assert has_element?(
             failed_view,
             "#patterns-latest-discovery .tc-pattern-run-status",
             "FAILED · NO EVIDENCE"
           )

    assert has_element?(failed_view, "#patterns-scan-notice[role='alert']", "Existing evidence")
    refute has_element?(failed_view, "#patterns-feedback[role='alert']")
    refute has_element?(failed_view, "#patterns-axes")
  end

  test "mounting an active scan polls through terminal failure and restores refresh", %{
    conn: conn
  } do
    assert {:ok, scan} = Patterns.request_scan(%{}, origin: "console")

    {:ok, view, _html} = live(conn, "/patterns")

    assert has_element?(view, "#patterns-refresh[disabled]", "queued")

    raw = Patterns.get_scan(scan["scan_id"])
    assert {:ok, _failed} = ScanRequests.fail(raw["id"], "bounded provider failure")

    assert eventually(fn ->
             has_element?(view, "#patterns-scan-notice[role='alert']") and
               has_element?(view, "#patterns-refresh:not([disabled])", "refresh evidence")
           end)
  end

  defp v2_run(opts \\ []) do
    window_to = Keyword.get(opts, :window_to, "2026-03-31")

    %{
      "scan_kind" => "canonical",
      "authoritative" => true,
      "status" => "completed",
      "algorithm_version" => "patterns-v2",
      "evidence_model_version" => 2,
      "window_from" => Date.add(Date.from_iso8601!(window_to), -364) |> Date.to_iso8601(),
      "window_to" => window_to,
      "readiness" => %{
        "status" => "ready",
        "day_count" => 365,
        "eligible_hypotheses" => 8,
        "declared_hypotheses" => 12,
        "training_null_shifts" => 499,
        "holdout_null_shifts" => 499
      },
      "rejection_funnel" => %{},
      "feature_coverage" => %{},
      "warnings" => [],
      "source_aggregates" => [
        %{
          "source_name" => "health.sleep",
          "state" => "ready",
          "observed_days" => 292,
          "expected_days" => 365,
          "coverage" => 0.8
        },
        %{
          "source_name" => "routine.caffeine",
          "state" => "ready",
          "observed_days" => 219,
          "expected_days" => 365,
          "coverage" => 0.6
        },
        %{"source_name" => "calendar", "state" => "skipped", "reason_code" => "skipped"}
      ]
    }
  end

  defp v2_candidate(index, opts \\ []) do
    state = Keyword.get(opts, :state, "recurring")
    coverage = Keyword.get(opts, :coverage, 0.33)

    holdout_status =
      if(state == "recurring", do: "holdout_passed", else: "holdout_effect_too_small")

    %{
      "fingerprint" => "candidate-#{index}",
      "semantic_fingerprint" => "semantic-#{index}",
      "pattern_type" => "lagged_association",
      "factor_key" => "routine.factor_#{index}",
      "outcome_key" => "health.outcome_#{index}",
      "lag_days" => 1,
      "source_key" => "health.sleep",
      "window_from" => "2025-04-01",
      "window_to" => "2026-03-31",
      "evidence_state" => state,
      "evidence" => %{
        "factor_label" => if(index == 1, do: "caffeine after 18:00", else: "factor #{index}"),
        "factor_domain" => "routine",
        "outcome_label" => if(index == 1, do: "sleep duration", else: "outcome #{index}"),
        "outcome_domain" => "health",
        "direction" => "negative",
        "n" => 120,
        "coverage" => coverage,
        "spearman_r" => -0.31,
        "adjusted_spearman_r" => -0.28,
        "familywise_p" => 0.02,
        "evidence_history" => Keyword.get(opts, :history, []),
        "factor_sources" => ["routine.caffeine"],
        "outcome_sources" => ["health.sleep"],
        "readiness" => %{
          "n" => 120,
          "coverage" => coverage,
          "covered_months" => 11,
          "training_n" => 91,
          "holdout_n" => 29
        },
        "training" => %{
          "status" => "training_passed",
          "adjusted_spearman_r" => -0.29,
          "familywise_p" => 0.02
        },
        "holdout" => %{
          "status" => holdout_status,
          "adjusted_spearman_r" => -0.25,
          "familywise_p" => 0.04
        }
      },
      "summary" => %{
        "text" =>
          if(index == 1,
            do: "Late caffeine associated with shorter sleep",
            else: "Factor #{index} associated with outcome #{index}"
          ),
        "direction" => "negative",
        "n" => 120
      }
    }
  end

  defp evaluation(index, opts \\ []) do
    decision = Keyword.get(opts, :decision, "hit")

    %{
      "semantic_fingerprint" => "semantic-#{index}",
      "factor" => "routine.factor_#{index}",
      "outcome" => "health.outcome_#{index}",
      "lag_days" => 1,
      "decision" => decision,
      "reason" => decision,
      "direction" => "negative",
      "n" => 120,
      "coverage" => 0.33,
      "factor_sources" => ["routine.caffeine"],
      "outcome_sources" => ["health.sleep"]
    }
  end

  defp legacy_candidate(index) do
    %{
      "fingerprint" => "legacy-#{index}",
      "pattern_type" => "lagged_association",
      "factor_key" => "legacy.factor_#{index}",
      "outcome_key" => "legacy.outcome_#{index}",
      "lag_days" => 1,
      "source_key" => "legacy.source",
      "window_from" => "2025-04-01",
      "window_to" => "2026-03-31",
      "evidence_state" => "recurring",
      "evidence" => %{"n" => 90, "coverage" => 0.25, "spearman_r" => -0.3, "q_value" => 0.04},
      "summary" => %{"text" => "Legacy factor #{index} associated with legacy outcome #{index}"}
    }
  end

  defp evidence_history(count) do
    Enum.map(1..count, fn index ->
      %{
        "observed_at" => "2026-0#{index}-01",
        "evidence_state" => if(index > 3, do: "robust", else: "recurring"),
        "n" => 80 + index,
        "association" => -0.2 - index / 100,
        "familywise_p" => 0.01 * index
      }
    end)
  end

  defp row_count(html) do
    ~r/<article\s[^>]*id="pattern-card-\d+"/
    |> Regex.scan(html)
    |> length()
  end

  defp eventually(predicate, attempts \\ 300)

  defp eventually(predicate, 0), do: predicate.()

  defp eventually(predicate, attempts) do
    if predicate.() do
      true
    else
      receive do
      after
        10 -> eventually(predicate, attempts - 1)
      end
    end
  end
end
