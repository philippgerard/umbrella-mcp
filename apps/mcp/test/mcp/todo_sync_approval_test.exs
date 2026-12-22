defmodule Mcp.TodoSyncApprovalTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers
  require Ecto.Query

  alias Mcp.Approvals
  alias Mcp.Approvals.Executor
  alias Mcp.Approvals.PendingAction
  alias Mcp.Repos.Approvals, as: ApprovalsRepo
  alias Mcp.Repos.Todos, as: Repo
  alias Mcp.Todos

  @base "https://dav.example.test/SOGo/dav/user/Calendar/"

  setup_all do
    db =
      Path.join(
        System.tmp_dir!(),
        "todo_sync_approval_test_#{System.unique_integer([:positive])}.db"
      )

    unless Process.whereis(Repo) do
      start_supervised!({Repo, database: db, pool_size: 1})
    end

    on_exit(fn -> File.rm(db) end)
    :ok
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    for repo <- [ApprovalsRepo, Mcp.Repos.Oban] do
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    end

    Todos.install_schema!()
    Repo.query!("DELETE FROM todo_sync_runs")
    Repo.query!("DELETE FROM todos")

    Application.put_env(:mcp, :caldav_base_url, @base)
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")

    on_exit(fn ->
      Application.delete_env(:mcp, :caldav_base_url)
      Application.delete_env(:mcp, :caldav_username)
      Application.delete_env(:mcp, :caldav_password)
      Application.delete_env(:mcp, :caldav_request)
      Application.delete_env(:mcp, :todos_default_calendar)
    end)

    :ok
  end

  test "todo.sync queues one job and pushes a checked update without creating an approval" do
    insert_clean_remote!("task-1", "Original title", "Personal", href("task-1"), "etag-1")
    assert {:ok, _} = Todos.update("task-1", %{"title" => "Dirty title"})
    owner = self()
    approvals_before = ApprovalsRepo.aggregate(PendingAction, :count, :id)
    writer = frame(["todo:write"], "todo-agent")
    reader = frame(["todo:read"], "todo-agent")

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical("task-1", "Original title"), href("task-1")))

      :put, url, headers, body ->
        send(owner, {:todo_write, url, headers, body})
        resp(204, "", [{"etag", "etag-2"}])
    end)

    assert {:ok,
            %{"status" => "accepted", "job_id" => job_id, "poll_with" => "todo_status"} = receipt} =
             call_tool(Mcp.Tools.TodoSync, %{calendar: "Personal"}, writer)

    assert {:ok, ^receipt} = call_tool(Mcp.Tools.TodoSync, %{calendar: "Personal"}, writer)
    refute_received {:todo_write, _, _, _}
    assert ApprovalsRepo.aggregate(PendingAction, :count, :id) == approvals_before

    assert {:ok, %{"job_id" => ^job_id, "status" => "queued"}} =
             call_tool(Mcp.Tools.TodoStatus, %{job_id: job_id}, reader)

    assert {:error, "No such Todo sync job"} =
             call_tool(
               Mcp.Tools.TodoStatus,
               %{job_id: job_id},
               frame(["todo:read"], "another-agent")
             )

    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :todos)
    assert_received {:todo_write, url, headers, body}
    assert url == href("task-1")
    assert {"if-match", "\"etag-1\""} in headers
    assert body =~ "SUMMARY:Dirty title"

    assert {:ok, %{"job_id" => ^job_id, "status" => "completed"}} =
             call_tool(Mcp.Tools.TodoStatus, %{job_id: job_id}, reader)

    assert %{"status" => "ok", "pushed_count" => 1} = last_sync_run()
    assert ApprovalsRepo.aggregate(PendingAction, :count, :id) == approvals_before
  end

  test "an incomplete remote read fails the queued job without writing or retrying" do
    assert {:ok, _} = Todos.create(%{"title" => "Local only"})
    caller = frame(["todo:read", "todo:write"])

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(500, "failed read")

      method, _url, _headers, _body ->
        flunk("unexpected CalDAV request: #{method}")
    end)

    assert {:ok, %{"job_id" => job_id}} =
             call_tool(Mcp.Tools.TodoSync, %{calendar: "Personal"}, caller)

    assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :todos)
    assert %Oban.Job{attempt: 1, max_attempts: 1} = Mcp.Repos.Oban.get!(Oban.Job, job_id)

    assert {:ok, %{"job_id" => ^job_id, "status" => "failed"}} =
             call_tool(Mcp.Tools.TodoStatus, %{job_id: job_id}, caller)

    assert %{"status" => "partial", "pushed_count" => 0} = last_sync_run()
  end

  test "sync plans multiple creates from the same complete discovery" do
    owner = self()
    Application.put_env(:mcp, :todos_default_calendar, "Personal")
    assert {:ok, _} = Todos.create(%{"title" => "First"})
    assert {:ok, _} = Todos.create(%{"title" => "Second"})

    stub_caldav(fn method, _url, _headers, body ->
      send(owner, {:dav_request, method})

      case method do
        "PROPFIND" ->
          if body =~ "calendar-home-set",
            do: resp(207, home_xml()),
            else: resp(207, calendars_xml())

        "REPORT" ->
          resp(207, report_xml([]))
      end
    end)

    assert {:write_plan, %{"plan" => [first, second]}} = Todos.sync_plan()
    assert first["href"] != second["href"]

    for action <- [first, second] do
      assert action["operation"] == "create"
      assert action["calendar_url"] == @base <> "personal/"
      assert action["if_none_match"] == "*"
    end

    assert_received {:dav_request, "PROPFIND"}
    assert_received {:dav_request, "PROPFIND"}
    assert_received {:dav_request, "REPORT"}
    refute_received {:dav_request, _}
  end

  test "todo approval status polling returns public state without staged payload bytes" do
    pending = stage_dirty_update!("task-2", "Changed title", "todo-status")

    assert {:ok, status} =
             call_tool(
               Mcp.Tools.TodoCheckApprovalStatus,
               %{request_id: pending["request_id"]},
               frame([], "todo-status")
             )

    assert status["status"] == "pending"
    assert status["tool"] == "todo.sync"
    assert status["request_id"] == pending["request_id"]
    refute Map.has_key?(status, "plan")
    refute Map.has_key?(status, "payload")
    refute inspect(status) =~ "BEGIN:VCALENDAR"
  end

  test "todo.sync executor sends the exact staged bytes and If-Match precondition" do
    pending = stage_dirty_update!("task-3", "Executor title")
    payload = pending_payload(pending)
    [%{"operation" => "update"} = action] = payload["plan"]
    assert action["row_fingerprint"] == row_fingerprint(row!("task-3"))
    owner = self()

    stub_caldav(fn
      :put, url, headers, body ->
        send(owner, {:executor_put, url, headers, body})
        resp(200, "", [{"etag", "\"etag-next\""}])
    end)

    assert {:ok, %{"pushed_count" => 1, "complete" => true}} = Executor.run("todo.sync", payload)

    assert_receive {:executor_put, url, headers, body}
    assert url == action["href"]
    assert {"if-match", "\"etag-1\""} in headers
    assert body == action["ical"]

    assert {:ok, %{"todo" => clean}} = Todos.get("task-3")
    assert clean["sync_state"] == "clean"
    assert clean["caldav"]["etag"] == "\"etag-next\""
  end

  test "todo.sync executor returns drift without CalDAV writes when a staged row changed" do
    pending = stage_dirty_update!("task-4", "Prepared title")
    payload = pending_payload(pending)
    assert {:ok, %{"todo" => changed}} = Todos.update("task-4", %{"title" => "Later title"})
    assert changed["local_revision"] == 3
    owner = self()

    stub_caldav(fn
      method, url, headers, body when method in [:put, :delete] ->
        send(owner, {:stale_write, method, url, headers, body})
        resp(500, "stale write")
    end)

    assert {:error, :drift} = Executor.run("todo.sync", payload)
    refute_received {:stale_write, _, _, _, _}
  end

  test "todo.sync executor preflights every staged row before the first CalDAV write" do
    pending = stage_two_dirty_updates!()
    payload = pending_payload(pending)
    assert [_, _] = payload["plan"]
    assert {:ok, _} = Todos.update("task-b", %{"title" => "Changed after staging"})
    owner = self()

    stub_caldav(fn
      method, url, headers, body when method in [:put, :delete] ->
        send(owner, {:write_before_full_preflight, method, url, headers, body})
        resp(500, "must not write")
    end)

    assert {:error, :drift} = Executor.run("todo.sync", payload)
    refute_received {:write_before_full_preflight, _, _, _, _}
  end

  test "todo.sync revalidates each later action after an earlier request" do
    pending = stage_two_dirty_updates!()
    payload = pending_payload(pending)
    [first, second] = payload["plan"]
    first_href = first["href"]
    owner = self()

    stub_caldav(fn
      :put, url, headers, body when url == first_href ->
        send(owner, {:first_write, url, headers, body})

        assert {:ok, _} =
                 Todos.update(second["todo_public_id"], %{
                   "title" => "Changed while the first request was in flight"
                 })

        resp(200, "", [{"etag", "\"etag-first-next\""}])

      method, url, headers, body when method in [:put, :delete] ->
        send(owner, {:stale_second_write, method, url, headers, body})
        resp(500, "must not write the stale second action")
    end)

    assert {:error, :drift} = Executor.run("todo.sync", payload)
    assert_receive {:first_write, _, _, _}
    refute_received {:stale_second_write, _, _, _, _}

    assert {:ok, %{"todo" => first_todo}} = Todos.get(first["todo_public_id"])
    assert {:ok, %{"todo" => second_todo}} = Todos.get(second["todo_public_id"])
    assert first_todo["sync_state"] == "clean"
    assert second_todo["sync_state"] == "dirty"
  end

  test "todo.sync verifies the stored VTODO when a successful PUT omits its ETag" do
    pending = stage_dirty_update!("task-no-etag", "Changed without response ETag")
    payload = pending_payload(pending)
    [action] = payload["plan"]

    stub_caldav(fn
      :put, _url, _headers, _body ->
        resp(200, "")

      :get, url, _headers, _body ->
        assert url == action["href"]
        resp(200, action["ical"], [{"etag", "\"etag-verified\""}])
    end)

    assert {:ok, %{"pushed_count" => 1}} = Executor.run("todo.sync", payload)

    assert {:ok, %{"todo" => todo}} = Todos.get("task-no-etag")
    assert todo["sync_state"] == "clean"
    assert todo["sync_error"] == nil
    assert todo["caldav"]["etag"] == "\"etag-verified\""
  end

  test "todo.sync stays dirty when no-ETag verification sees different remote content" do
    pending = stage_dirty_update!("task-no-etag-drift", "Approved title")
    payload = pending_payload(pending)

    stub_caldav(fn
      :put, _url, _headers, _body ->
        resp(200, "")

      :get, _url, _headers, _body ->
        resp(
          200,
          remote_todo_ical("task-no-etag-drift", "Different remote title"),
          [{"etag", "\"etag-different\""}]
        )
    end)

    assert {:error, message} = Executor.run("todo.sync", payload)
    assert message =~ "stored content differs from the planned change"

    assert {:ok, %{"todo" => todo}} = Todos.get("task-no-etag-drift")
    assert todo["sync_state"] == "dirty"
    assert todo["sync_error"] =~ "stored content differs from the planned change"
  end

  test "todo.sync diagnostics do not persist a failed PUT target or provider body" do
    pending = stage_dirty_update!("task-private-write-error", "Approved title")
    payload = pending_payload(pending)
    [action] = payload["plan"]
    provider_body = "REFLECTED_TASK_CONTENT_SENTINEL"

    stub_caldav(fn :put, _url, _headers, _body ->
      resp(503, provider_body)
    end)

    assert {:error, message} = Executor.run("todo.sync", payload)
    assert message =~ "HTTP 503"
    assert message =~ "remote outcome may be uncertain"
    refute message =~ action["href"]
    refute message =~ provider_body

    assert {:ok, %{"todo" => todo}} = Todos.get("task-private-write-error")
    assert todo["sync_state"] == "dirty"
    assert todo["sync_error"] == message

    run = last_sync_run()
    assert run["error"] == message
    refute run["error"] =~ action["href"]
    refute run["error"] =~ provider_body
  end

  test "todo.sync recovers an Open-Xchange create at its canonical UID href without replaying PUT" do
    assert {:ok, %{"todo" => todo}} =
             Todos.create(%{
               "title" => "Provider-normalized create",
               "description" => "Keep the portable fields",
               "project" => "Local project",
               "tags" => ["maintenance", "home"],
               "due_at" => "2026-09-01T08:00:00Z"
             })

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml([]))
    end)

    assert {:write_plan, payload} = Todos.sync_plan(%{calendar: "Personal"})
    assert [%{"operation" => "create"} = prepared] = payload["plan"]
    assert String.ends_with?(prepared["href"], "/#{prepared["uid"]}.ics")

    legacy_href = @base <> "personal/legacy-random-name.ics"
    canonical_href = @base <> "personal/#{prepared["uid"]}.ics"

    action =
      prepared
      |> Map.put("href", legacy_href)
      |> put_in(["provider", "href"], legacy_href)

    payload = Map.put(payload, "plan", [action])
    owner = self()
    normalized_ical = provider_normalized_ical(action["ical"])
    assert normalized_ical =~ "CATEGORIES:home,maintenance"

    stub_caldav(fn
      :put, ^legacy_href, headers, body ->
        send(owner, {:ox_put, headers, body})
        resp(201, "")

      :get, ^legacy_href, _headers, _body ->
        send(owner, :legacy_get)
        resp(404, "not found")

      "REPORT", url, _headers, _body ->
        send(owner, {:uid_report, url})
        resp(207, report_xml([{normalized_ical, canonical_href, "canonical-etag"}]))
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             Executor.run("todo.sync", payload)

    assert_received {:ox_put, headers, body}
    assert {"if-none-match", "*"} in headers
    assert body == action["ical"]
    assert_received :legacy_get
    assert_received {:uid_report, url}
    assert url == @base <> "personal/"
    refute_received {:ox_put, _, _}

    assert {:ok, %{"todo" => synced}} = Todos.get(todo["id"])
    assert synced["sync_state"] == "clean"
    assert synced["sync_error"] == nil
    assert synced["project"] == "Local project"
    assert synced["caldav"]["href"] == canonical_href
    assert synced["caldav"]["etag"] == "canonical-etag"
  end

  test "todo.sync terminalizes its run before an executor exception propagates" do
    pending = stage_dirty_update!("task-executor-raise", "Approved title")
    payload = pending_payload(pending)

    stub_caldav(fn :put, _url, _headers, _body ->
      raise "synthetic executor crash"
    end)

    assert_raise RuntimeError, "synthetic executor crash", fn ->
      Executor.run("todo.sync", payload)
    end

    assert_interrupted_run()
    assert {:ok, %{"todo" => todo}} = Todos.get("task-executor-raise")
    assert todo["sync_state"] == "dirty"
  end

  test "todo.sync terminalizes its run before an executor exit propagates" do
    pending = stage_dirty_update!("task-executor-exit", "Approved title")
    payload = pending_payload(pending)

    stub_caldav(fn :put, _url, _headers, _body ->
      exit(:synthetic_executor_exit)
    end)

    assert catch_exit(Executor.run("todo.sync", payload)) == :synthetic_executor_exit
    assert_interrupted_run()
    assert {:ok, %{"todo" => todo}} = Todos.get("task-executor-exit")
    assert todo["sync_state"] == "dirty"
  end

  test "boot recovery closes abandoned runs without replaying or changing approval authority" do
    pending = stage_dirty_update!("task-boot-recovery", "Approved title")
    request_id = pending["request_id"]

    {1, nil} =
      ApprovalsRepo.update_all(
        Ecto.Query.from(p in PendingAction, where: p.id == ^request_id),
        set: [status: "executed", executed_at: System.system_time(:second)]
      )

    before_approval = Approvals.get(request_id)
    before_approval_count = ApprovalsRepo.aggregate(PendingAction, :count, :id)

    Repo.query!("""
    INSERT INTO todo_sync_runs
      (status, complete, pushed_count, pulled_count, tombstone_count, conflict_count)
    VALUES ('running', 0, 1, 2, 3, 4)
    """)

    stub_caldav(fn _method, _url, _headers, _body ->
      flunk("boot recovery must not contact CalDAV")
    end)

    start_supervised!({Mcp.Todos.SyncRunBoot, name: nil})

    recovered = last_sync_run()
    assert recovered["status"] == "interrupted"
    assert recovered["complete"] == 0
    assert recovered["finished_at"]

    assert recovered["error"] ==
             "Todo sync was interrupted; remote outcome may be partial and requires a fresh sync"

    assert recovered["pushed_count"] == 1
    assert recovered["pulled_count"] == 2
    assert recovered["tombstone_count"] == 3
    assert recovered["conflict_count"] == 4

    assert {:ok, 0} = Todos.recover_abandoned_sync_runs()
    assert last_sync_run() == recovered

    after_approval = Approvals.get(request_id)
    assert after_approval.status == "executed"
    assert after_approval.outcome_json == nil
    assert after_approval.payload_json == before_approval.payload_json
    assert after_approval.payload_sha256 == before_approval.payload_sha256
    assert ApprovalsRepo.aggregate(PendingAction, :count, :id) == before_approval_count

    assert {:ok, %{"todo" => todo}} = Todos.get("task-boot-recovery")
    assert todo["sync_state"] == "dirty"
    assert %{restart: :temporary} = Mcp.Todos.SyncRunBoot.child_spec([])
  end

  defp stage_dirty_update!(id, title, connection_id \\ nil) do
    insert_clean_remote!(id, "Original title", "Personal", href(id), "etag-1")
    assert {:ok, _} = Todos.update(id, %{"title" => title})

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical(id, "Original title"), href(id)))
    end)

    stage_legacy_sync!(connection_id)
  end

  defp stage_two_dirty_updates! do
    insert_clean_remote!("task-a", "Original A", "Personal", href("task-a"), "etag-a")
    insert_clean_remote!("task-b", "Original B", "Personal", href("task-b"), "etag-b")
    assert {:ok, _} = Todos.update("task-a", %{"title" => "Dirty A"})
    assert {:ok, _} = Todos.update("task-b", %{"title" => "Dirty B"})

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(
          207,
          report_xml([
            {remote_todo_ical("task-a", "Original A"), href("task-a"), "etag-a"},
            {remote_todo_ical("task-b", "Original B"), href("task-b"), "etag-b"}
          ])
        )
    end)

    stage_legacy_sync!(nil)
  end

  defp stage_legacy_sync!(connection_id) do
    assert {:write_plan, payload} = Todos.sync_plan(%{calendar: "Personal"})
    assert {:ok, row} = Approvals.stage("todo.sync", payload, connection_id: connection_id)
    %{"request_id" => row.id}
  end

  defp pending_payload(%{"request_id" => id}),
    do: Approvals.get(id) |> Approvals.resolved_payload()

  defp assert_interrupted_run do
    run = last_sync_run()
    assert run["status"] == "interrupted"
    assert run["complete"] == 0
    assert run["finished_at"]
    assert run["pushed_count"] == 0
    assert run["pulled_count"] == 0
    assert run["tombstone_count"] == 0
    assert run["conflict_count"] == 0

    assert run["error"] ==
             "Todo sync was interrupted; remote outcome may be partial and requires a fresh sync"
  end

  defp last_sync_run do
    %{rows: [row], columns: columns} =
      Repo.query!("SELECT * FROM todo_sync_runs ORDER BY id DESC LIMIT 1")

    columns |> Enum.zip(row) |> Map.new()
  end

  defp insert_clean_remote!(id, title, calendar, remote_href, etag) do
    Repo.query!(
      """
      INSERT INTO todos
        (public_id, uid, title, status, tags_json, sync_state, caldav_calendar,
         caldav_calendar_url, caldav_uid, caldav_href, caldav_etag)
      VALUES (?, ?, ?, 'open', '[]', 'clean', ?, ?, ?, ?, ?)
      """,
      [id, id, title, calendar, calendar_url(remote_href), id, remote_href, etag]
    )
  end

  defp row!(id) do
    %{rows: [row], columns: columns} =
      Repo.query!("SELECT * FROM todos WHERE public_id = ?", [id])

    columns |> Enum.zip(row) |> Map.new()
  end

  defp row_fingerprint(row) do
    row
    |> Map.take([
      "public_id",
      "uid",
      "title",
      "description",
      "status",
      "priority",
      "defer_at",
      "due_at",
      "completed_at",
      "project",
      "parent_id",
      "tags_json",
      "recurrence",
      "deleted_at",
      "deletion_reason",
      "local_revision",
      "sync_state",
      "caldav_calendar",
      "caldav_calendar_url",
      "caldav_uid",
      "caldav_href",
      "caldav_etag",
      "caldav_sequence"
    ])
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp stub_caldav(fun), do: Application.put_env(:mcp, :caldav_request, fun)

  defp resp(status, body, headers \\ []),
    do: {:ok, %Finch.Response{status: status, body: body, headers: headers}}

  defp href(id), do: @base <> "personal/#{id}.ics"

  defp calendar_url(remote_href) do
    uri = URI.parse(remote_href)
    URI.to_string(%{uri | path: Path.dirname(uri.path) <> "/", query: nil, fragment: nil})
  end

  defp home_xml do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>/SOGo/dav/user/</d:href><d:propstat><d:prop>
        <d:current-user-principal><d:href>/SOGo/dav/user/</d:href></d:current-user-principal>
        <c:calendar-home-set><d:href>/SOGo/dav/user/Calendar/</d:href></c:calendar-home-set>
      </d:prop></d:propstat></d:response>
    </d:multistatus>
    """
  end

  defp calendars_xml do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>/SOGo/dav/user/Calendar/personal/</d:href><d:propstat><d:prop>
        <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
        <d:displayname>Personal</d:displayname>
        <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
      </d:prop></d:propstat></d:response>
    </d:multistatus>
    """
  end

  defp report_xml(ical, remote_href), do: report_xml([{ical, remote_href, "etag-1"}])

  defp report_xml(items) when is_list(items) do
    responses =
      Enum.map_join(items, "\n", fn {ical, remote_href, etag} ->
        path = URI.parse(remote_href).path

        """
        <d:response><d:href>#{path}</d:href><d:propstat><d:prop>
          <d:getetag>"#{etag}"</d:getetag><c:calendar-data>#{ical}</c:calendar-data>
        </d:prop></d:propstat></d:response>
        """
      end)

    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      #{responses}
    </d:multistatus>
    """
  end

  defp remote_todo_ical(uid, title) do
    """
    BEGIN:VCALENDAR
    BEGIN:VTODO
    UID:#{uid}
    SUMMARY:#{title}
    STATUS:NEEDS-ACTION
    END:VTODO
    END:VCALENDAR
    """
  end

  defp provider_normalized_ical(ical) do
    ical
    |> String.split("\r\n")
    |> Enum.reject(fn line ->
      String.starts_with?(line, "X-MCP-PROJECT:") or
        String.starts_with?(line, "RELATED-TO:") or String.starts_with?(line, "SEQUENCE:")
    end)
    |> Enum.map(&reverse_provider_categories/1)
    |> Enum.join("\r\n")
  end

  defp reverse_provider_categories("CATEGORIES:" <> categories),
    do: "CATEGORIES:" <> (categories |> String.split(",") |> Enum.reverse() |> Enum.join(","))

  defp reverse_provider_categories(line), do: line
end
