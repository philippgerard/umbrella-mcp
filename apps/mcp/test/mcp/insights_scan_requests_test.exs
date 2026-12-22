defmodule Mcp.Insights.ScanRequestsTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Insights.{DiscoveryWorker, PatternDiscovery, PatternLedger, ScanRequests}

  setup do
    owners =
      for repo <- [Mcp.Repos.Insights, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_source = Application.get_env(:mcp, :insights_feature_source)
    previous_scanner = Application.get_env(:mcp, :insights_pattern_scanner)

    on_exit(fn ->
      restore_feature_source(previous_source)
      restore_pattern_scanner(previous_scanner)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "canonical requests coalesce and repair the request-to-Oban crash window" do
    assert {:ok, first} = ScanRequests.request(%{}, origin: "console")
    assert first["accepted"]
    refute first["duplicate"]

    request = ScanRequests.get(first["scan_id"])
    assert is_integer(request["oban_job_id"])
    assert_enqueued(worker: DiscoveryWorker, args: %{"request_id" => request["id"]})

    Mcp.Repos.Insights.query!(
      "UPDATE pattern_scan_requests SET oban_job_id = NULL WHERE id = ?",
      [request["id"]]
    )

    assert {:ok, duplicate} = ScanRequests.request(%{}, origin: "mcp")
    assert duplicate["scan_id"] == first["scan_id"]
    assert duplicate["duplicate"]
    assert is_integer(ScanRequests.get(request["id"])["oban_job_id"])
  end

  test "terminal interactive canonical requests share the rolling budget after active coalescing" do
    for sequence <- 1..5 do
      origin = if rem(sequence, 2) == 0, do: "console", else: "mcp"
      assert {:ok, receipt} = ScanRequests.request(%{}, origin: origin)
      request = ScanRequests.get(receipt["scan_id"])
      assert {:ok, _finished} = ScanRequests.finish(request["id"], "completed", nil)
    end

    assert {:ok, sixth} = ScanRequests.request(%{}, origin: "console")
    refute sixth["duplicate"]

    assert {:ok, coalesced} = ScanRequests.request(%{}, origin: "mcp")
    assert coalesced["duplicate"]
    assert coalesced["scan_id"] == sixth["scan_id"]

    sixth_request = ScanRequests.get(sixth["scan_id"])
    assert {:ok, _finished} = ScanRequests.finish(sixth_request["id"], "completed", nil)

    assert {:error, "pattern scan hourly limit reached"} =
             ScanRequests.request(%{}, origin: "mcp")
  end

  test "an exact active diagnostic retry coalesces but a competing diagnostic is rejected" do
    params = %{"from" => "2025-01-01", "to" => "2025-12-31"}

    assert {:ok, first} = ScanRequests.request(params, origin: "mcp")
    refute first["duplicate"]

    assert {:ok, retry} = ScanRequests.request(params, origin: "console")
    assert retry["duplicate"]
    assert retry["scan_id"] == first["scan_id"]

    assert {:error, "another diagnostic pattern scan is already active"} =
             ScanRequests.request(%{"from" => "2025-02-01", "to" => "2025-12-31"},
               origin: "mcp"
             )

    assert %{rows: [[1]]} =
             Mcp.Repos.Insights.query!(
               "SELECT COUNT(*) FROM pattern_scan_requests WHERE scan_kind = 'diagnostic'",
               []
             )

    assert %{rows: [[1]]} =
             Mcp.Repos.Oban.query!(
               "SELECT COUNT(*) FROM oban_jobs",
               []
             )
  end

  test "interactive admission enforces a rolling six-per-hour budget and excludes enqueue failures" do
    receipts =
      for day <- 1..6 do
        date = "2025-01-#{String.pad_leading(to_string(day), 2, "0")}"
        assert {:ok, receipt} = ScanRequests.request(%{"from" => date, "to" => date})
        request = ScanRequests.get(receipt["scan_id"])
        assert {:ok, _finished} = ScanRequests.finish(request["id"], "completed", nil)
        receipt
      end

    assert {:error, "pattern scan hourly limit reached"} =
             ScanRequests.request(%{"from" => "2025-01-07", "to" => "2025-01-07"})

    first_request = receipts |> hd() |> Map.fetch!("scan_id") |> ScanRequests.get()
    assert {:ok, _failed} = ScanRequests.fail(first_request["id"], :queue_error, "enqueue_failed")

    assert {:ok, admitted} =
             ScanRequests.request(%{"from" => "2025-01-07", "to" => "2025-01-07"})

    refute admitted["duplicate"]

    admitted_request = ScanRequests.get(admitted["scan_id"])
    assert {:ok, _finished} = ScanRequests.finish(admitted_request["id"], "completed", nil)

    old = System.system_time(:millisecond) - 60 * 60 * 1_000 - 1

    Mcp.Repos.Insights.query!(
      "UPDATE pattern_scan_requests SET requested_at = ? WHERE scan_kind = 'diagnostic'",
      [old]
    )

    assert {:ok, next_hour} =
             ScanRequests.request(%{"from" => "2025-01-08", "to" => "2025-01-08"})

    refute next_hour["duplicate"]
  end

  test "canonical and diagnostic admissions consume one combined interactive budget" do
    for sequence <- 1..3 do
      assert {:ok, canonical} = ScanRequests.request(%{}, origin: "console")
      canonical_request = ScanRequests.get(canonical["scan_id"])
      assert {:ok, _finished} = ScanRequests.finish(canonical_request["id"], "completed", nil)

      date = "2025-02-#{String.pad_leading(to_string(sequence), 2, "0")}"

      assert {:ok, diagnostic} =
               ScanRequests.request(%{"from" => date, "to" => date}, origin: "mcp")

      diagnostic_request = ScanRequests.get(diagnostic["scan_id"])

      assert {:ok, _finished} =
               ScanRequests.finish(diagnostic_request["id"], "completed", nil)
    end

    assert {:error, "pattern scan hourly limit reached"} =
             ScanRequests.request(%{}, origin: "console")

    assert {:error, "pattern scan hourly limit reached"} =
             ScanRequests.request(%{"from" => "2025-02-04", "to" => "2025-02-04"},
               origin: "mcp"
             )
  end

  test "trusted scheduled canonicals keep their cadence but request params cannot claim that origin" do
    assert {:ok, first_scheduled} =
             ScanRequests.request(%{}, origin: "scheduled", scan_kind: "canonical")

    first_request = ScanRequests.get(first_scheduled["scan_id"])
    assert first_request["origin"] == "scheduled"
    assert {:ok, _finished} = ScanRequests.finish(first_request["id"], "completed", nil)

    assert {:ok, second_scheduled} =
             ScanRequests.request(%{}, origin: "scheduled", scan_kind: "canonical")

    refute second_scheduled["duplicate"]
    refute second_scheduled["scan_id"] == first_scheduled["scan_id"]

    second_request = ScanRequests.get(second_scheduled["scan_id"])
    assert {:ok, _finished} = ScanRequests.finish(second_request["id"], "completed", nil)

    for day <- 1..6 do
      date = "2025-03-#{String.pad_leading(to_string(day), 2, "0")}"
      assert {:ok, receipt} = ScanRequests.request(%{"from" => date, "to" => date})
      request = ScanRequests.get(receipt["scan_id"])
      assert {:ok, _finished} = ScanRequests.finish(request["id"], "completed", nil)
    end

    assert {:error, "pattern scan hourly limit reached"} =
             ScanRequests.request(%{"origin" => "scheduled"})

    assert {:ok, scheduled_after_limit} =
             ScanRequests.request(%{}, origin: "scheduled", scan_kind: "canonical")

    refute scheduled_after_limit["duplicate"]
  end

  test "an active diagnostic does not change canonical admission or coalescing" do
    assert {:ok, diagnostic} =
             ScanRequests.request(%{"from" => "2025-01-01", "to" => "2025-12-31"})

    assert diagnostic["scan_kind"] == "diagnostic"

    assert {:ok, canonical} = ScanRequests.request(%{}, origin: "console")
    refute canonical["duplicate"]
    assert canonical["scan_kind"] == "canonical"

    assert {:ok, canonical_retry} = ScanRequests.request(%{}, origin: "mcp")
    assert canonical_retry["duplicate"]
    assert canonical_retry["scan_id"] == canonical["scan_id"]
  end

  test "direct request and run calls reject an invalid source pin before work or persistence" do
    invalid_source = "WHOOP"

    assert {:error, message} =
             ScanRequests.request(%{
               "from" => "2025-01-01",
               "to" => "2025-12-31",
               "source" => invalid_source
             })

    assert message =~ "1..80-byte lower-case slug"

    assert {:error, ^message} =
             PatternDiscovery.run(
               %{
                 "from" => "2025-01-01",
                 "to" => "2025-12-31",
                 "source" => invalid_source
               },
               feature_source: fn _from, _to, _opts -> flunk("feature source must not run") end
             )

    assert %{rows: [[0]]} =
             Mcp.Repos.Insights.query!("SELECT COUNT(*) FROM pattern_scan_requests", [])

    assert %{rows: [[0]]} = Mcp.Repos.Oban.query!("SELECT COUNT(*) FROM oban_jobs", [])
  end

  test "public and persisted failures never retain secret-like exception text" do
    assert {:ok, receipt} = ScanRequests.request(%{}, origin: "console")
    request = ScanRequests.get(receipt["scan_id"])
    secret = "token=owner-secret path-marker=private/provider.json"

    assert {:ok, failed} = ScanRequests.fail(request["id"], RuntimeError.exception(secret))
    refute inspect(failed) =~ "owner-secret"
    refute inspect(failed) =~ "private/provider.json"

    assert {:ok, public} = ScanRequests.status(receipt["scan_id"])
    assert public["error_summary"] == "Pattern scan failed before completion."
    refute inspect(public) =~ "owner-secret"

    assert %{rows: [[summary]]} =
             Mcp.Repos.Insights.query!(
               "SELECT error_summary FROM pattern_scan_requests WHERE id = ?",
               [request["id"]]
             )

    refute summary =~ "owner-secret"
  end

  test "a retry reconciles a persisted terminal run instead of scanning twice" do
    assert {:ok, receipt} = ScanRequests.request(%{}, origin: "console")
    request = ScanRequests.get(receipt["scan_id"])

    assert {:ok, _running} = ScanRequests.claim(request["id"], request["oban_job_id"])

    assert {:ok, persisted} =
             PatternLedger.record(
               %{
                 "scan_request_id" => request["id"],
                 "scan_kind" => "canonical",
                 "authoritative" => false,
                 "status" => "completed",
                 "algorithm_version" => "patterns-v2",
                 "evidence_model_version" => 2,
                 "window_from" => "2025-01-01",
                 "window_to" => "2025-12-31",
                 "readiness" => %{"status" => "not_ready"}
               },
               [],
               []
             )

    job = %Oban.Job{
      id: request["oban_job_id"],
      args: %{"request_id" => request["id"]},
      attempt: 2,
      max_attempts: 3
    }

    assert :ok = DiscoveryWorker.perform(job)

    assert {:ok, status} = ScanRequests.status(receipt["scan_id"])
    assert status["state"] == "completed"
    assert status["terminal_run_id"] == persisted["run"]["id"]

    assert %{rows: [[1]]} =
             Mcp.Repos.Insights.query!(
               "SELECT COUNT(*) FROM pattern_runs WHERE scan_request_id = ?",
               [request["id"]]
             )
  end

  test "request worker attaches a terminal non-ready canonical run" do
    Application.put_env(:mcp, :insights_feature_source, fn _from, _to, _opts ->
      {:ok,
       %{
         "version" => 2,
         "days" => [],
         "definitions" => [],
         "sources_skipped" => [],
         "truncated" => []
       }}
    end)

    assert {:ok, receipt} = ScanRequests.request(%{}, origin: "console")
    request = ScanRequests.get(receipt["scan_id"])

    assert :ok =
             DiscoveryWorker.perform(%Oban.Job{
               id: request["oban_job_id"],
               args: %{"request_id" => request["id"]},
               attempt: 1,
               max_attempts: 3
             })

    assert {:ok, status} = ScanRequests.status(receipt["scan_id"])
    assert status["state"] == "completed"
    assert is_integer(status["terminal_run_id"])
    assert PatternLedger.get_run(status["terminal_run_id"])["readiness"]["status"] == "not_ready"
  end

  test "raised attempts retry generically and the final attempt fails the durable receipt" do
    Application.put_env(:mcp, :insights_feature_source, fn _from, _to, _opts ->
      {:ok,
       %{
         "version" => 2,
         "days" => [],
         "definitions" => [],
         "sources_skipped" => [],
         "truncated" => []
       }}
    end)

    Application.put_env(:mcp, :insights_pattern_scanner, fn _matrix, _opts ->
      raise "token=owner-secret path-marker=private/provider.json"
    end)

    assert {:ok, receipt} = ScanRequests.request(%{}, origin: "console")
    request = ScanRequests.get(receipt["scan_id"])

    job = %Oban.Job{
      id: request["oban_job_id"],
      args: %{"request_id" => request["id"]},
      attempt: 1,
      max_attempts: 3
    }

    assert {:error, "pattern scan failed"} = DiscoveryWorker.perform(job)
    assert {:ok, retrying} = ScanRequests.status(receipt["scan_id"])
    assert retrying["state"] == "retrying"
    assert retrying["error_summary"] == "Pattern scan failed before completion."
    refute inspect(retrying) =~ "owner-secret"

    assert {:discard, "pattern scan failed"} =
             DiscoveryWorker.perform(%{job | attempt: job.max_attempts})

    assert {:ok, failed} = ScanRequests.status(receipt["scan_id"])
    assert failed["state"] == "failed"
    assert failed["error_summary"] == "Pattern scan failed before completion."
    refute inspect(failed) =~ "private/provider.json"

    assert {:ok, next_receipt} = ScanRequests.request(%{}, origin: "mcp")
    refute next_receipt["duplicate"]
    refute next_receipt["scan_id"] == receipt["scan_id"]
  end

  test "an exhausted killed delivery is repaired once and unblocks canonical enqueue" do
    assert {:ok, receipt} = ScanRequests.request(%{}, origin: "console")
    request = ScanRequests.get(receipt["scan_id"])

    assert {:ok, _running} = ScanRequests.claim(request["id"], request["oban_job_id"])

    Mcp.Repos.Oban.query!(
      "UPDATE oban_jobs SET state = 'discarded', attempt = max_attempts WHERE id = ?",
      [request["oban_job_id"]]
    )

    assert {:ok, next_receipt} = ScanRequests.request(%{}, origin: "mcp")
    refute next_receipt["duplicate"]
    refute next_receipt["scan_id"] == receipt["scan_id"]

    assert {:ok, failed} = ScanRequests.status(receipt["scan_id"])
    assert failed["state"] == "failed"
    assert failed["error_code"] == "scan_failed"
    assert failed["error_summary"] == "Pattern scan failed before completion."

    assert {:ok, same_failed} = ScanRequests.status(receipt["scan_id"])
    assert same_failed == failed
  end

  defp restore_feature_source(nil), do: Application.delete_env(:mcp, :insights_feature_source)

  defp restore_feature_source(source),
    do: Application.put_env(:mcp, :insights_feature_source, source)

  defp restore_pattern_scanner(nil), do: Application.delete_env(:mcp, :insights_pattern_scanner)

  defp restore_pattern_scanner(scanner),
    do: Application.put_env(:mcp, :insights_pattern_scanner, scanner)
end
