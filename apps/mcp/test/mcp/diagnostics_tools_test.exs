defmodule Mcp.DiagnosticsToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Tools

  @tools [
    Tools.DiagnosticsListSources,
    Tools.DiagnosticsGetSourceSnapshot,
    Tools.DiagnosticsListSyncFailures,
    Tools.DiagnosticsGetSyncFailure
  ]

  setup do
    health_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Health, shared: true)

    diagnostics_owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.SyncDiagnostics, shared: true)

    previous_providers = Application.fetch_env(:mcp, :diagnostics_providers)
    previous_reader = Application.fetch_env(:mcp, :sync_failures_read)

    Application.put_env(:mcp, :diagnostics_providers, [
      Mcp.Health.Provider.Whoop,
      Mcp.Health.Provider.Withings
    ])

    Application.delete_env(:mcp, :sync_failures_read)
    Mcp.Repos.SyncDiagnostics.delete_all(Mcp.SyncFailures.Failure)

    on_exit(fn ->
      restore_env(:diagnostics_providers, previous_providers)
      restore_env(:sync_failures_read, previous_reader)

      Ecto.Adapters.SQL.Sandbox.stop_owner(diagnostics_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(health_owner)
    end)

    :ok
  end

  test "lists registered sources and returns a bounded current snapshot" do
    assert {:ok, _tokens} =
             Mcp.Health.Providers.save_tokens(:whoop, %{
               access_token: "test-access-token",
               refresh_token: "test-refresh-token",
               expires_at: System.system_time(:millisecond) + 3_600_000,
               scope:
                 "read:recovery access_token=scope-sensitive " <>
                   "https://example.test/scope?token=query-sensitive " <>
                   String.duplicate("long-scope ", 100)
             })

    assert {:ok, %{"count" => 2, "sources" => sources}} =
             call_tool(Tools.DiagnosticsListSources)

    source = Enum.find(sources, &(&1["source_id"] == "whoop"))
    withings = Enum.find(sources, &(&1["source_id"] == "withings"))

    assert source["mcp"] == "health"
    assert source["source_id"] == "whoop"
    assert source["name"] == "Whoop"
    assert source["group"] == "health"
    assert source["available"] == true
    assert source["configured"] == false
    assert source["failure_history_available"] == true
    assert source["failure_count"] == 0
    assert source["provider_scope"] =~ "access_token=[REDACTED]"
    assert source["provider_scope"] =~ "https://example.test/scope"
    refute source["provider_scope"] =~ "scope-sensitive"
    refute source["provider_scope"] =~ "query-sensitive"
    refute source["provider_scope"] =~ "?token="
    assert String.length(source["provider_scope"]) <= 500

    assert withings["mcp"] == "health"
    assert withings["name"] == "Withings"
    assert withings["available"] == true
    assert withings["failure_history_available"] == true

    for forbidden <- ["account", "last_error", "manage_url", "details", "sync", "tokens"] do
      refute Map.has_key?(source, forbidden)
    end

    assert {:ok, snapshot} =
             call_tool(Tools.DiagnosticsGetSourceSnapshot, %{
               mcp: "health",
               source_id: "whoop"
             })

    assert snapshot["source_id"] == "whoop"
    assert snapshot["latest_failure"] == nil
    assert snapshot["retention"]["max_age_days"] == 30
    assert snapshot["retention"]["max_runs_per_source_resource"] == 20

    assert {:ok, _failure} =
             Mcp.SyncFailures.record(%{
               mcp: "health",
               source_id: "withings",
               resource: "measurements",
               outcome: "partial",
               summary: "one measurement lane failed",
               errors: [%{component: "blood_pressure", message: "temporarily unavailable"}]
             })

    assert {:ok, withings_snapshot} =
             call_tool(Tools.DiagnosticsGetSourceSnapshot, %{
               mcp: "health",
               source_id: "withings"
             })

    assert withings_snapshot["failure_count"] == 1
    assert withings_snapshot["latest_failure"]["resource"] == "measurements"
  end

  test "lists redacted run summaries and lazily returns structured component errors" do
    assert {:ok, stored} =
             Mcp.SyncFailures.record(%{
               mcp: "health",
               source_id: "whoop",
               resource: "cycles_workouts",
               outcome: "failed",
               summary:
                 "refresh failed https://api.example.test/oauth?access_token=secret Authorization: Bearer token",
               errors: [
                 %{
                   phase: "oauth_refresh",
                   kind: "http_error",
                   message: "provider rejected owner@example.com password=hunter2",
                   http_status: 502,
                   code: "rotation_outcome_unknown",
                   retryable: false,
                   response_body: "private provider payload"
                 }
               ],
               row_count: 0,
               duration_ms: 11_600
             })

    assert {:ok, listed} =
             call_tool(Tools.DiagnosticsListSyncFailures, %{
               mcp: "health",
               source_id: "whoop",
               resource: "cycles_workouts",
               limit: 100
             })

    assert listed["count"] == 1
    assert [summary] = listed["failures"]
    assert summary["id"] == stored.id
    assert summary["resource"] == "cycles_workouts"
    assert summary["error_count"] == 1
    refute Map.has_key?(summary, "errors")
    refute Map.has_key?(summary, "errors_json")

    assert {:ok, detail} =
             call_tool(Tools.DiagnosticsGetSyncFailure, %{id: stored.id})

    assert detail["id"] == stored.id
    assert [error] = detail["errors"]
    assert error["phase"] == "oauth_refresh"
    assert error["http_status"] == 502
    assert error["code"] == "rotation_outcome_unknown"
    refute Map.has_key?(error, "response_body")

    serialized = Jason.encode!(detail)

    for secret <- [
          "access_token=secret",
          "Bearer token",
          "owner@example.com",
          "hunter2",
          "private provider payload"
        ] do
      refute serialized =~ secret
    end

    assert {:ok, snapshot} =
             call_tool(Tools.DiagnosticsGetSourceSnapshot, %{
               mcp: "health",
               source_id: "whoop"
             })

    assert snapshot["failure_count"] == 1
    assert snapshot["latest_failure"]["id"] == stored.id
    refute Map.has_key?(snapshot["latest_failure"], "errors")
  end

  test "re-applies the disclosure allowlist to legacy or directly inserted rows" do
    direct =
      Mcp.Repos.SyncDiagnostics.insert!(
        Mcp.SyncFailures.Failure.changeset(%Mcp.SyncFailures.Failure{}, %{
          mcp: "health",
          source_id: "whoop",
          resource: "cycles?token=resource-secret",
          outcome: "failed",
          summary:
            "owner@example.com failed at https://api.example.test/cycles?access_token=summary-secret",
          errors_json:
            Jason.encode!([
              %{
                "phase" => "fetch",
                "message" =>
                  "Bearer message-secret at https://api.example.test/cycles?token=query-secret",
                "url" => "https://user:pass@api.example.test/cycles?token=url-secret#debug",
                "response_body" => "private provider payload",
                "headers" => %{"authorization" => "Bearer header-secret"}
              }
            ]),
          error_count: 1,
          occurred_at: System.system_time(:millisecond)
        })
      )

    assert {:ok, detail} =
             call_tool(Tools.DiagnosticsGetSyncFailure, %{id: direct.id})

    assert detail["resource"] == "cycles"
    assert detail["summary"] =~ "[REDACTED_EMAIL]"
    assert [error] = detail["errors"]
    assert error["phase"] == "fetch"
    assert error["url"] == "https://api.example.test/cycles"
    refute Map.has_key?(error, "response_body")
    refute Map.has_key?(error, "headers")

    serialized = Jason.encode!(detail)

    for secret <- [
          "resource-secret",
          "owner@example.com",
          "summary-secret",
          "message-secret",
          "query-secret",
          "user:pass",
          "url-secret",
          "private provider payload",
          "header-secret"
        ] do
      refute serialized =~ secret
    end

    refute serialized =~ "?access_token="
    refute serialized =~ "?token="
  end

  test "clamps history to 20 rows and preserves exact resource filtering" do
    base = System.system_time(:millisecond) - 60_000

    for {resource, offset} <- [{"cycles", 0}, {"sleep", 100}] do
      for index <- 1..12 do
        assert {:ok, _failure} =
                 Mcp.SyncFailures.record(%{
                   mcp: "health",
                   source_id: "whoop",
                   resource: resource,
                   outcome: "failed",
                   summary: "#{resource} failure #{index}",
                   errors: [%{message: "temporary failure"}],
                   occurred_at: base + offset + index
                 })
      end
    end

    assert {:ok, all} =
             call_tool(Tools.DiagnosticsListSyncFailures, %{
               mcp: "health",
               source_id: "whoop",
               limit: 100
             })

    assert all["count"] == 20
    assert length(all["failures"]) == 20

    assert {:ok, cycles} =
             call_tool(Tools.DiagnosticsListSyncFailures, %{
               mcp: "health",
               source_id: "whoop",
               resource: "cycles",
               limit: 100
             })

    assert cycles["count"] == 12
    assert Enum.all?(cycles["failures"], &(&1["resource"] == "cycles"))
  end

  test "distinguishes an unavailable diagnostics store from empty history" do
    Application.put_env(:mcp, :sync_failures_read, fn _operation, _fallback ->
      raise "diagnostics store unavailable"
    end)

    assert {:ok, %{"sources" => sources}} = call_tool(Tools.DiagnosticsListSources)
    assert Enum.all?(sources, &(&1["failure_history_available"] == false))
    assert Enum.all?(sources, &(not Map.has_key?(&1, "failure_count")))

    assert {:error, message} =
             call_tool(Tools.DiagnosticsGetSourceSnapshot, %{
               mcp: "health",
               source_id: "whoop"
             })

    assert message =~ "diagnostics_unavailable"

    assert {:error, message} =
             call_tool(Tools.DiagnosticsListSyncFailures, %{
               mcp: "health",
               source_id: "whoop"
             })

    assert message =~ "diagnostics_unavailable"

    assert {:error, message} = call_tool(Tools.DiagnosticsGetSyncFailure, %{id: 1})
    assert message =~ "diagnostics_unavailable"
  end

  test "unknown or expired diagnostic rows fail closed" do
    assert {:error, message} =
             call_tool(Tools.DiagnosticsListSyncFailures, %{
               mcp: "health",
               source_id: "unknown"
             })

    assert message =~ "diagnostic_source_not_found"

    assert {:error, message} =
             call_tool(Tools.DiagnosticsGetSourceSnapshot, %{
               mcp: "unknown",
               source_id: "whoop"
             })

    assert message =~ "diagnostic_source_not_found"

    assert {:error, message} = call_tool(Tools.DiagnosticsGetSyncFailure, %{id: 999_999})
    assert message =~ "diagnostic_failure_not_found"

    expired =
      Mcp.Repos.SyncDiagnostics.insert!(
        Mcp.SyncFailures.Failure.changeset(%Mcp.SyncFailures.Failure{}, %{
          mcp: "health",
          source_id: "whoop",
          resource: "cycles_workouts",
          outcome: "failed",
          summary: "expired failure",
          errors_json: ~s([{"message":"expired"}]),
          error_count: 1,
          occurred_at: System.system_time(:millisecond) - 31 * 86_400_000
        })
      )

    assert {:error, message} = call_tool(Tools.DiagnosticsGetSyncFailure, %{id: expired.id})
    assert message =~ "diagnostic_failure_not_found"
  end

  test "diagnostic reads are scope-gated, read-only, and never delegated action policies" do
    for tool <- @tools do
      Code.ensure_loaded!(tool)
      assert tool.scopes() == ["diagnostics:read"]
      assert tool.annotations()["readOnlyHint"] == true
      refute function_exported?(tool, :policy, 0)
      refute tool.name() in Mcp.Registry.sensitive_tools()
      refute tool.name() in Mcp.Registry.auto_grantable_tools()
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:mcp, key)
end
