defmodule Mcp.Insights.ScanTasks do
  @moduledoc """
  MCP 2026-07-28 task handles for the existing durable pattern scan.

  A caller can stop following its scan without cancelling an Oban job shared
  with another connection, the Console, or the scheduler. Each task is bound
  to the authenticated subject and client across MCP requests and restarts.
  """

  alias Anubis.Server.{Frame, Response}
  alias Mcp.Auth.Connection
  alias Mcp.Insights.{DiscoveryWorker, Patterns, ScanRequests}
  alias Mcp.Repos.Insights, as: Repo

  @extension "io.modelcontextprotocol/tasks"
  @ttl_ms :timer.hours(24)
  @complete %{"resultType" => "complete"}
  @not_found {:error, -32602, "Task not found"}
  @denied {:error, -32602, "insufficient_scope"}
  defp read_scopes, do: Mcp.Tools.InsightsGetPatternScan.scopes()
  defp submit_scopes, do: read_scopes() ++ Mcp.Tools.InsightsDiscoverPatterns.scopes()

  def negotiated_owner(%Frame{context: %{protocol_version: "2026-07-28"}} = frame) do
    if is_map(Frame.client_extension(frame, @extension)) and
         Frame.has_all_scopes?(frame, submit_scopes()) do
      Connection.owner_key(Frame.authorization(frame))
    end
  end

  def negotiated_owner(_frame), do: nil

  # Runs inside the scan admission transaction, before its Oban handoff.
  @doc false
  def attach(scan_request_id, owner) do
    now = System.system_time(:millisecond)
    Repo.query!("DELETE FROM pattern_scan_tasks WHERE created_at <= ?", [now - @ttl_ms])

    Repo.query!(
      """
      INSERT INTO pattern_scan_tasks (id, scan_request_id, owner_key, created_at)
      VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING
      """,
      [Ecto.UUID.generate(), scan_request_id, owner, now]
    )

    %{rows: [[id, created]]} =
      Repo.query!(
        """
        SELECT id, created_at FROM pattern_scan_tasks
        WHERE scan_request_id = ? AND owner_key = ? AND cancelled_at IS NULL
        """,
        [scan_request_id, owner]
      )

    fields(id, created, created, "working") |> Map.put("resultType", "task")
  end

  def dispatch(method, %{"taskId" => id} = params, claims)
      when method in ["tasks/get", "tasks/cancel", "tasks/update"] and is_binary(id) do
    required = if method == "tasks/cancel", do: submit_scopes(), else: read_scopes()

    owner = Connection.owner_key(claims)

    if owner && Enum.all?(required, &(&1 in granted_scopes(claims))) do
      # Serialize terminal worker commits with cancellation and reads of the
      # handle, including reconciliation of an already terminal Oban delivery.
      {:ok, result} =
        Repo.transaction(
          fn ->
            with {:ok, task} <- find_task(id, owner), do: perform(method, params, task)
          end,
          mode: :immediate
        )

      result
    else
      @denied
    end
  end

  def dispatch(_method, _params, _claims), do: {:error, -32602, "Invalid task parameters"}

  defp granted_scopes(%{scopes: scopes}) when is_list(scopes), do: scopes
  defp granted_scopes(%{scope: scope}) when is_binary(scope), do: String.split(scope)
  defp granted_scopes(_claims), do: []

  defp find_task(id, owner) do
    case Repo.query!(
           """
           SELECT scan_request_id, created_at, cancelled_at FROM pattern_scan_tasks
           WHERE id = ? AND owner_key = ? AND created_at > ?
           """,
           [id, owner, System.system_time(:millisecond) - @ttl_ms]
         ).rows do
      [[scan_id, created, cancelled]] ->
        {:ok, %{id: id, scan_id: scan_id, created: created, cancelled: cancelled}}

      [] ->
        @not_found
    end
  end

  defp perform("tasks/update", %{"inputResponses" => responses}, _task) when is_map(responses),
    do: {:ok, @complete}

  defp perform("tasks/update", _params, _task),
    do: {:error, -32602, "Invalid task inputResponses"}

  defp perform("tasks/cancel", _params, task) do
    # The SQL predicate orders cancellation against a worker's terminal commit.
    # Whichever commits first determines the caller's terminal result.
    Repo.query!(
      """
      UPDATE pattern_scan_tasks SET cancelled_at = ?
      WHERE id = ? AND cancelled_at IS NULL AND EXISTS (
        SELECT 1 FROM pattern_scan_requests WHERE id = pattern_scan_tasks.scan_request_id
        AND state IN ('queued', 'running', 'retrying')
      )
      """,
      [System.system_time(:millisecond), task.id]
    )

    {:ok, @complete}
  end

  defp perform("tasks/get", _params, %{cancelled: cancelled} = task) when is_integer(cancelled),
    do: {:ok, Map.merge(@complete, fields(task.id, task.created, cancelled, "cancelled"))}

  defp perform("tasks/get", _params, task) do
    case ScanRequests.get(task.scan_id) do
      nil ->
        @not_found

      scan ->
        scan =
          case DiscoveryWorker.reconcile_delivery(scan) do
            {:terminal, reconciled} -> reconciled
            :active -> scan
          end

        result = task_state(task, scan)
        {:ok, Map.merge(@complete, result)}
    end
  end

  defp task_state(task, %{"state" => state} = scan) when state in ~w(completed partial failed) do
    summary = ScanRequests.public_status(scan)

    result =
      case scan["terminal_run_id"] && Patterns.get_run(scan["terminal_run_id"]) do
        nil -> summary
        run -> Map.put(summary, "run", Map.take(run, ~w(id status authoritative readiness)))
      end

    # Tool-level failures are completed CallToolResults under the extension.
    tool_result =
      Response.tool()
      |> Response.json(result)
      |> Response.to_protocol()
      |> Map.merge(%{"resultType" => "complete", "isError" => state == "failed"})

    fields(task.id, task.created, scan["updated_at"], "completed")
    |> Map.put("result", tool_result)
  end

  defp task_state(task, scan) do
    fields(task.id, task.created, scan["updated_at"], "working")
    |> Map.put("statusMessage", scan["state"])
  end

  defp fields(id, created, updated, status) do
    %{
      "taskId" => id,
      "status" => status,
      "createdAt" => timestamp(created),
      "lastUpdatedAt" => timestamp(max(updated, created)),
      "ttlMs" => @ttl_ms,
      "pollIntervalMs" => 2_000
    }
  end

  defp timestamp(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
