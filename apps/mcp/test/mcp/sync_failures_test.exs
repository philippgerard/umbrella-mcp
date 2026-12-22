defmodule Mcp.SyncFailuresTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.SyncDiagnostics, as: Repo
  alias Mcp.SyncFailures
  alias Mcp.SyncFailures.Failure

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous_recorder = Application.get_env(:mcp, :sync_failures_record)
    Application.delete_env(:mcp, :sync_failures_record)

    on_exit(fn ->
      if previous_recorder do
        Application.put_env(:mcp, :sync_failures_record, previous_recorder)
      else
        Application.delete_env(:mcp, :sync_failures_record)
      end

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    Repo.delete_all(Failure)
    :ok
  end

  test "stores failed and partial runs only and summarizes retained history" do
    assert :ignored =
             SyncFailures.record(%{
               mcp: "health",
               source_id: "whoop",
               resource: "api",
               outcome: "ok",
               summary: "everything worked",
               errors: []
             })

    assert Repo.aggregate(Failure, :count, :id) == 0

    assert {:ok, failed} =
             record_failure(%{
               outcome: :failed,
               summary: "cycle fetch failed",
               errors: [%{phase: "fetch", message: "timeout"}]
             })

    assert failed.outcome == "failed"
    assert failed.errors == [%{"message" => "timeout", "phase" => "fetch"}]

    assert {:ok, partial} =
             record_failure(%{
               outcome: "partial",
               summary: "one component failed",
               errors: [%{component: "sleep", message: "unavailable"}]
             })

    assert partial.outcome == "partial"

    assert %{count: 2, latest: latest} = SyncFailures.summary("health", "whoop")
    assert latest.id == partial.id
    assert Enum.map(SyncFailures.recent("health", "whoop"), & &1.id) == [partial.id, failed.id]
  end

  test "round-trips bounded structured errors and centrally redacts sensitive input" do
    sensitive_summary =
      "GET https://api.example.test/cycles?token=url-secret#trace for owner@example.com " <>
        "Authorization: Bearer auth-secret password=hunter2 api_key=key-secret"

    errors = [
      %{
        phase: "fetch",
        resource: "cycles",
        kind: "http_error",
        message:
          "Bearer component-secret at https://api.example.test/cycles?access_token=query-secret#x " <>
            "for private@example.com client_secret=client-secret",
        http_status: 401,
        retryable: true,
        url: "https://user:pass@api.example.test/cycles?token=url-field-secret#debug",
        raw_payload: %{"token" => "payload-secret"},
        body: "body-secret",
        headers: %{"authorization" => "Bearer header-secret"},
        latitude: 52.520_008,
        longitude: 13.404_954,
        location: "private-home-location",
        response_body: "open-meteo-private-response"
      }
      | for(
          index <- 2..22,
          do: %{component: "part-#{index}", message: String.duplicate("x", 1_100)}
        )
    ]

    assert {:ok, failure} =
             record_failure(%{
               summary: sensitive_summary,
               errors: errors,
               row_count: 7,
               duration_ms: 42
             })

    assert failure.error_count == 22
    assert length(failure.errors) == 20
    assert failure.row_count == 7
    assert failure.duration_ms == 42

    first = hd(failure.errors)
    assert first["phase"] == "fetch"
    assert first["resource"] == "cycles"
    assert first["kind"] == "http_error"
    assert first["http_status"] == 401
    assert first["retryable"] == true
    assert first["url"] == "https://api.example.test/cycles"
    refute Map.has_key?(first, "raw_payload")
    refute Map.has_key?(first, "body")
    refute Map.has_key?(first, "headers")
    refute Map.has_key?(first, "latitude")
    refute Map.has_key?(first, "longitude")
    refute Map.has_key?(first, "location")
    refute Map.has_key?(first, "response_body")

    stored_text = failure.summary <> failure.errors_json

    for secret <- [
          "url-secret",
          "owner@example.com",
          "auth-secret",
          "hunter2",
          "key-secret",
          "component-secret",
          "query-secret",
          "private@example.com",
          "client-secret",
          "url-field-secret",
          "user:pass",
          "payload-secret",
          "body-secret",
          "header-secret",
          "private-home-location",
          "open-meteo-private-response"
        ] do
      refute stored_text =~ secret
    end

    assert stored_text =~ "[REDACTED]"
    assert stored_text =~ "[REDACTED_EMAIL]"
    assert String.length(failure.summary) <= 1_000
    assert Enum.all?(failure.errors, fn error -> String.length(error["message"]) <= 1_000 end)

    [round_tripped] = SyncFailures.recent("health", "whoop", resource: "api", limit: 1)
    assert round_tripped.errors == failure.errors
  end

  test "keeps the newest 20 runs independently per source and resource" do
    base = System.system_time(:millisecond) - 60_000

    for index <- 1..21 do
      assert {:ok, _} =
               record_failure(%{
                 summary: "whoop api run #{index}",
                 occurred_at: base + index,
                 resource: "api"
               })
    end

    for index <- 1..4 do
      assert {:ok, _} =
               record_failure(%{
                 summary: "whoop journal run #{index}",
                 occurred_at: base + 100 + index,
                 resource: "journal"
               })
    end

    for index <- 1..3 do
      assert {:ok, _} =
               record_failure(%{
                 source_id: "withings",
                 summary: "withings api run #{index}",
                 occurred_at: base + 200 + index,
                 resource: "api"
               })
    end

    whoop = SyncFailures.recent("health", "whoop", limit: 100)
    assert length(whoop) == 24
    refute Enum.any?(whoop, &(&1.summary == "whoop api run 1"))
    assert Enum.count(whoop, &(&1.resource == "api")) == 20
    assert Enum.count(whoop, &(&1.resource == "journal")) == 4

    assert length(SyncFailures.recent("health", "withings", limit: 100)) == 3
  end

  test "groups failed attempts by job and resource without displacing older runs" do
    now = System.system_time(:millisecond)
    recording = %{oban_job_id: 42}

    assert {:ok, legacy} = record_failure(%{occurred_at: now - 100})
    assert {:ok, first} = record_failure(Map.put(recording, :occurred_at, now - 99))

    for attempt <- 2..22 do
      assert {:ok, %{id: id}} =
               record_failure(
                 Map.merge(recording, %{
                   occurred_at: now - 99 + attempt,
                   summary: "failure #{attempt}",
                   errors: [%{message: "provider unavailable", attempt: attempt}]
                 })
               )

      assert id == first.id
    end

    assert {:ok, other_job} = record_failure(%{oban_job_id: 43, occurred_at: now - 1})
    assert {:ok, other_resource} = record_failure(Map.put(recording, :resource, "journal"))

    assert [latest_job, grouped, oldest] = SyncFailures.recent("health", "whoop", resource: "api")
    assert latest_job.id == other_job.id
    assert oldest.id == legacy.id
    assert grouped.id == first.id
    assert grouped.error_count == 22
    assert grouped.summary == "failure 22"
    assert grouped.occurred_at == now - 77
    assert Enum.map(grouped.errors, & &1["attempt"]) == Enum.to_list(22..3//-1)
    assert %Failure{oban_job_id: nil} = SyncFailures.for_disclosure(grouped)
    assert [%{id: journal_id}] = SyncFailures.recent("health", "whoop", resource: "journal")
    assert journal_id == other_resource.id
  end

  test "prunes rows older than 30 days and excludes them from reads" do
    now = System.system_time(:millisecond)

    assert {:ok, _} =
             record_failure(%{summary: "current failure", occurred_at: now})

    assert {:ok, _} =
             record_failure(%{
               summary: "expired failure",
               occurred_at: now - 31 * 86_400_000
             })

    assert [%{summary: "current failure"}] = SyncFailures.recent("health", "whoop")
    assert Repo.aggregate(Failure, :count, :id) == 1
  end

  test "summary hides expired rows and the daily worker physically removes them" do
    now = System.system_time(:millisecond)

    Repo.insert!(
      Failure.changeset(%Failure{}, %{
        mcp: "health",
        source_id: "whoop",
        resource: "api",
        outcome: "failed",
        summary: "expired failure",
        errors_json: ~s([{"message":"expired"}]),
        error_count: 1,
        occurred_at: now - 31 * 86_400_000
      })
    )

    assert Repo.aggregate(Failure, :count, :id) == 1
    assert SyncFailures.recent("health", "whoop") == []
    assert SyncFailures.summary("health", "whoop") == %{count: 0, latest: nil}

    assert :ok = Mcp.SyncFailures.PruneWorker.perform(%Oban.Job{args: %{}})
    assert Repo.aggregate(Failure, :count, :id) == 0
  end

  test "a crashing injected recorder remains fail-soft" do
    Application.put_env(:mcp, :sync_failures_record, fn _attrs ->
      raise "private recorder crash"
    end)

    assert {:error, :unavailable} = record_failure(%{})
    assert Repo.aggregate(Failure, :count, :id) == 0
  end

  test "invalid input is fail-soft" do
    assert {:error, :invalid} =
             SyncFailures.record(%{
               mcp: nil,
               source_id: "whoop",
               resource: "api",
               outcome: "failed"
             })

    assert :ignored = SyncFailures.record(%{outcome: "success"})
    assert {:error, :invalid} = SyncFailures.record(:not_a_map)
    assert Repo.aggregate(Failure, :count, :id) == 0
  end

  defp record_failure(overrides) do
    Map.merge(
      %{
        mcp: "health",
        source_id: "whoop",
        resource: "api",
        outcome: "failed",
        summary: "sync failed",
        errors: [%{message: "provider unavailable"}]
      },
      overrides
    )
    |> SyncFailures.record()
  end
end
