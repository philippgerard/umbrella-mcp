defmodule Mcp.Insights.ScanTasksTest do
  use ExUnit.Case, async: false

  alias Anubis.Server.{Authorization, Context, Frame}
  alias Mcp.Insights.{ScanRequests, ScanTasks}
  alias Mcp.Tools.InsightsDiscoverPatterns

  @claims %{sub: "owner", client_id: "test-client", scope: "insights:read insights:write"}
  @caps %{"extensions" => %{"io.modelcontextprotocol/tasks" => %{}}}
  @complete %{"resultType" => "complete"}

  setup do
    owners =
      for repo <- [Mcp.Repos.Insights, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  test "legacy, non-advertising and write-only callers still receive the durable scan receipt" do
    for frame <- [
          frame(@claims, "2025-11-25", @caps),
          frame(@claims, "2026-07-28", %{}),
          frame(%{@claims | scope: "insights:write"}, "2026-07-28", @caps)
        ] do
      assert {:ok, %{"scan_id" => id, "accepted" => true}} =
               Mcp.ToolHelpers.call_tool(InsightsDiscoverPatterns, %{}, frame)

      assert ScanRequests.get(id)
    end

    assert %{rows: [[0]]} = Mcp.Repos.Insights.query!("SELECT COUNT(*) FROM pattern_scan_tasks")
  end

  test "callers share one retrying job, see only their own handles and cancel independently" do
    assert %{"taskId" => first_id, "status" => "working", "resultType" => "task"} = start(@claims)
    assert %{"taskId" => ^first_id} = start(@claims)

    other = %{@claims | client_id: "other"}
    assert %{"taskId" => second_id} = start(other)
    refute second_id == first_id

    assert [%{"id" => scan_id}] = ScanRequests.list()
    assert %{rows: [[1]]} = Mcp.Repos.Oban.query!("SELECT COUNT(*) FROM oban_jobs")
    assert {:ok, _} = ScanRequests.retry(scan_id, "provider error")

    assert {:ok, %{"statusMessage" => "retrying", "status" => "working"}} =
             call("get", first_id, @claims)

    assert {:error, -32602, "Task not found"} = call("get", first_id, other)
    assert {:error, -32602, "Task not found"} = call("get", first_id, %{@claims | sub: "another"})
    assert {:error, -32602, "Task not found"} = call("cancel", first_id, other)

    assert {:error, -32602, "insufficient_scope"} =
             call("get", first_id, %{@claims | scope: "insights:write"})

    assert {:error, -32602, "insufficient_scope"} =
             call("cancel", first_id, %{@claims | scope: "insights:read"})

    assert {:ok, @complete} = call("cancel", first_id, @claims)
    assert {:ok, @complete} = call("cancel", first_id, @claims)
    assert {:ok, %{"status" => "cancelled"}} = call("get", first_id, @claims)
    assert {:ok, %{"status" => "working"}} = call("get", second_id, other)

    assert {:ok, _} = ScanRequests.fail(scan_id, "internal payload")
    assert {:ok, @complete} = call("cancel", second_id, other)

    assert {:ok, %{"status" => "completed", "result" => tool_result}} =
             call("get", second_id, other)

    assert tool_result["isError"]
    assert [%{"text" => text}] = tool_result["content"]
    assert %{"state" => "failed", "error_code" => "scan_failed"} = Jason.decode!(text)
    refute text =~ "internal payload"
    assert {:ok, %{"status" => "cancelled"}} = call("get", first_id, @claims)
  end

  test "retention expires handles and new admissions prune expired rows" do
    task = start(@claims)
    id = task["taskId"]
    assert is_integer(task["pollIntervalMs"])
    assert {:ok, _, 0} = DateTime.from_iso8601(task["createdAt"])
    assert {:ok, _, 0} = DateTime.from_iso8601(task["lastUpdatedAt"])

    assert {:ok, @complete} =
             ScanTasks.dispatch(
               "tasks/update",
               %{"taskId" => id, "inputResponses" => %{}},
               @claims
             )

    assert {:error, -32602, _} = call("update", id, @claims)

    now = System.system_time(:millisecond)

    Mcp.Repos.Insights.query!("UPDATE pattern_scan_tasks SET created_at = ?", [
      now - task["ttlMs"]
    ])

    assert {:error, -32602, "Task not found"} = call("get", id, @claims)
    refute start(@claims)["taskId"] == id

    assert %{rows: []} =
             Mcp.Repos.Insights.query!("SELECT id FROM pattern_scan_tasks WHERE id = ?", [id])
  end

  test "service tokens with identical names have independent handles across authenticated requests" do
    one = %{
      sub: "service:sync",
      client_id: "service:sync",
      scope: @claims.scope,
      service_token_id: 1
    }

    two = %{one | service_token_id: 2}
    id = start(one)["taskId"]
    refute start(two)["taskId"] == id
    assert {:ok, %{"taskId" => ^id}} = call("get", id, one)
    assert {:error, -32602, "Task not found"} = call("get", id, two)

    assert {:error, -32602, "insufficient_scope"} =
             call("get", id, Map.delete(one, :service_token_id))
  end

  defp frame(claims, version, caps) do
    %Frame{
      context: %Context{
        auth: Authorization.normalize_claims(claims),
        protocol_version: version,
        client_capabilities: caps
      }
    }
  end

  defp start(claims) do
    {:reply, _, frame} = InsightsDiscoverPatterns.execute(%{}, frame(claims, "2026-07-28", @caps))
    Map.fetch!(frame.assigns, :native_scan_task)
  end

  defp call(action, id, claims),
    do: ScanTasks.dispatch("tasks/" <> action, %{"taskId" => id}, claims)
end
