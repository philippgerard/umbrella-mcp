defmodule Mcp.TodosTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Todos, as: Repo
  alias Mcp.Todos

  @base "https://dav.example.test/SOGo/dav/user/Calendar/"

  setup_all do
    db = Path.join(System.tmp_dir!(), "todos_test_#{System.unique_integer([:positive])}.db")

    unless Process.whereis(Repo) do
      start_supervised!({Repo, database: db, pool_size: 1})
    end

    on_exit(fn -> File.rm(db) end)
    :ok
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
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
      Application.delete_env(:mcp, :todos_reconciliation_hook)
    end)

    :ok
  end

  test "explicit creates default open while inferred creates can be proposed" do
    assert {:ok, %{"todo" => open}} = Todos.create(%{"title" => "Pay rent", "tags" => ["home"]})
    assert open["status"] == "open"
    assert open["sync_state"] == "local_only"
    assert open["tags"] == ["home"]

    assert {:ok, %{"todo" => proposed}} =
             Todos.create(%{"title" => "Maybe renew passport", "proposed" => true})

    assert proposed["status"] == "proposed"

    assert {:ok, %{"todos" => [listed]}} = Todos.list(%{"tag" => "home"})
    assert listed["id"] == open["id"]
  end

  test "tag filtering is exact even when a tag contains SQL LIKE wildcards" do
    assert {:ok, _} = Todos.create(%{"title" => "Percent", "tags" => ["100%"]})
    assert {:ok, _} = Todos.create(%{"title" => "Similar", "tags" => ["100x"]})

    assert {:ok, %{"todos" => [match]}} = Todos.list(%{"tag" => "100%"})
    assert match["title"] == "Percent"
  end

  test "complete and delete are local state changes, and tombstones reject mutation" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Ship docs"})
    assert {:ok, %{"todo" => done}} = Todos.complete(todo["id"])
    assert done["status"] == "completed"
    assert done["completed_at"]

    assert {:ok, %{"todo" => reopened}} = Todos.update(todo["id"], %{"status" => "open"})
    assert reopened["status"] == "open"
    assert reopened["completed_at"] == nil

    assert {:ok, %{"todo" => deleted}} = Todos.delete(todo["id"], "duplicate")
    assert deleted["deleted_at"]
    assert deleted["deletion_reason"] == "duplicate"

    assert {:error, update_error} = Todos.update(todo["id"], %{"title" => "Resurrected"})
    assert update_error =~ "todo is deleted"
    assert {:error, complete_error} = Todos.complete(todo["id"])
    assert complete_error =~ "todo is deleted"

    assert {:ok, %{"todos" => []}} = Todos.list()
    assert {:ok, %{"todos" => [with_deleted]}} = Todos.list(%{"include_deleted" => true})
    assert with_deleted["id"] == todo["id"]
  end

  test "titles are trimmed and integer inputs reject trailing junk" do
    assert {:ok, %{"todo" => todo}} =
             Todos.create(%{"title" => "  Pay rent  ", "priority" => "3"})

    assert todo["title"] == "Pay rent"
    assert todo["priority"] == 3

    assert {:error, "title is required"} = Todos.create(%{"title" => "   "})

    assert {:error, "priority must be an integer from 1 to 9"} =
             Todos.create(%{"title" => "Invalid priority", "priority" => "3junk"})
  end

  test "sync pulls remote VTODOs and tombstones clean linked rows only on complete reads" do
    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical("remote-1", "Remote task")))
    end)

    assert {:ok, %{"complete" => true, "pulled_count" => 1}} = sync()
    assert {:ok, %{"todos" => [todo]}} = Todos.list()
    assert todo["uid"] == "remote-1"
    assert todo["title"] == "Remote task"
    assert todo["sync_state"] == "clean"
    assert todo["caldav"]["href"] == @base <> "personal/remote-1.ics"
    assert todo["caldav"]["calendar_url"] == @base <> "personal/"

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())
    end)

    assert {:ok, %{"complete" => true, "tombstone_count" => 1}} = sync()
    assert {:ok, %{"todos" => []}} = Todos.list()
    assert {:ok, %{"todos" => [deleted]}} = Todos.list(%{"include_deleted" => true})
    assert deleted["deletion_reason"] == "remote_deleted"
  end

  test "remote normalization does not erase local project or parent metadata" do
    href = @base <> "personal/remote-1.ics"
    insert_clean_remote!("remote-1", "Original task", "Personal", href)

    Repo.query!(
      "UPDATE todos SET project = ?, parent_id = ? WHERE public_id = ?",
      ["Local project", "local-parent", "remote-1"]
    )

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical("remote-1", "Provider-updated task")))
    end)

    assert {:ok, %{"complete" => true, "pulled_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => todo}} = Todos.get("remote-1")
    assert todo["title"] == "Provider-updated task"
    assert todo["project"] == "Local project"
    assert todo["parent_id"] == "local-parent"
    assert todo["sync_state"] == "clean"
  end

  test "calendar-filtered sync tombstones only calendars completely read in that run" do
    insert_clean_remote!(
      "personal-1",
      "Removed personal task",
      "Personal",
      @base <> "personal/personal-1.ics"
    )

    insert_clean_remote!("work-1", "Preserved work task", "Work", @base <> "work/work-1.ics")

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", url, _headers, _body ->
        assert String.ends_with?(url, "/personal/")
        resp(207, empty_report_xml())
    end)

    assert {:ok, %{"complete" => true, "tombstone_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => personal}} = Todos.get("personal-1")
    assert {:ok, %{"todo" => work}} = Todos.get("work-1")
    assert personal["deleted_at"]
    assert personal["deletion_reason"] == "remote_deleted"
    assert work["deleted_at"] == nil
  end

  test "calendar-filtered sync does not push dirty rows from unread calendars" do
    insert_clean_remote!("work-1", "Original work task", "Work", @base <> "work/work-1.ics")
    assert {:ok, %{"todo" => dirty}} = Todos.update("work-1", %{"title" => "Dirty work task"})
    assert dirty["sync_state"] == "dirty"
    owner = self()

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      method, url, _headers, _body when method in [:put, :delete] ->
        send(owner, {:unsafe_cross_calendar_write, method, url})
        resp(500, "must not happen")
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 0}} =
             sync(%{"calendar" => "Personal"})

    refute_received {:unsafe_cross_calendar_write, _, _}
    assert {:ok, %{"todo" => still_dirty}} = Todos.get("work-1")
    assert still_dirty["title"] == "Dirty work task"
    assert still_dirty["sync_state"] == "dirty"
  end

  test "sync plan stages remote writes for approval instead of pushing inline" do
    insert_clean_remote!(
      "work-1",
      "Original work task",
      "Personal",
      @base <> "personal/work-1.ics"
    )

    assert {:ok, %{"todo" => dirty}} = Todos.update("work-1", %{"title" => "Dirty work task"})
    assert dirty["sync_state"] == "dirty"
    owner = self()

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical("work-1", "Original work task")))

      method, url, _headers, _body when method in [:put, :delete] ->
        send(owner, {:unsafe_cross_calendar_write, method, url})
        resp(500, "must not happen")
    end)

    assert {:write_plan, effect} = Todos.sync_plan(%{"calendar" => "Personal"})
    assert effect["calendar"] == "Personal"
    assert effect["plan"] |> Enum.count() == 1
    assert [action] = effect["plan"]
    assert action["operation"] == "update"
    assert action["todo_public_id"] == "work-1"
    assert action["local_revision"] == dirty["local_revision"]
    assert action["row_fingerprint"] =~ ~r/^[0-9a-f]{64}$/
    assert action["href"] == @base <> "personal/work-1.ics"
    assert action["if_match"] == "etag"
    assert action["ical"] =~ "SUMMARY:Dirty work task"
    assert effect["pushed_count"] == 0
    assert effect["pulled_count"] == 0
    assert effect["conflict_count"] == 0

    refute_received {:unsafe_cross_calendar_write, _, _}
  end

  test "remote reconciliation cannot overwrite a concurrent local update" do
    href = @base <> "personal/race-update.ics"
    insert_clean_remote!("race-update", "Original title", "Personal", href)
    owner = self()

    Application.put_env(:mcp, :todos_reconciliation_hook, fn
      :before_remote_update, %{"public_id" => "race-update"} ->
        Application.delete_env(:mcp, :todos_reconciliation_hook)

        assert {:ok, _} =
                 Todos.update("race-update", %{"title" => "Concurrent local title"})

      _event, _row ->
        :ok
    end)

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical("race-update", "Remote title")))

      method, url, _headers, _body when method in [:put, :delete] ->
        send(owner, {:unsafe_reconcile_write, method, url})
        resp(500, "must not happen")
    end)

    assert {:ok,
            %{
              "complete" => false,
              "concurrent_change_count" => 1,
              "pushed_count" => 0
            }} = Todos.sync_plan(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => todo}} = Todos.get("race-update")
    assert todo["title"] == "Concurrent local title"
    assert todo["sync_state"] == "dirty"
    refute_received {:unsafe_reconcile_write, _, _}
  end

  test "remote tombstoning cannot delete a concurrently edited local row" do
    href = @base <> "personal/race-tombstone.ics"
    insert_clean_remote!("race-tombstone", "Original title", "Personal", href)
    owner = self()

    Application.put_env(:mcp, :todos_reconciliation_hook, fn
      :before_remote_tombstone, %{"public_id" => "race-tombstone"} ->
        Application.delete_env(:mcp, :todos_reconciliation_hook)

        assert {:ok, _} =
                 Todos.update("race-tombstone", %{"title" => "Keep this local edit"})

      _event, _row ->
        :ok
    end)

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      method, url, _headers, _body when method in [:put, :delete] ->
        send(owner, {:unsafe_tombstone_write, method, url})
        resp(500, "must not happen")
    end)

    assert {:ok,
            %{
              "complete" => false,
              "concurrent_change_count" => 1,
              "pushed_count" => 0
            }} = Todos.sync_plan(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => todo}} = Todos.get("race-tombstone")
    assert todo["title"] == "Keep this local edit"
    assert todo["deleted_at"] == nil
    assert todo["sync_state"] == "dirty"
    refute_received {:unsafe_tombstone_write, _, _}
  end

  test "UID recovery cannot turn a concurrent local delete into a remote update" do
    assert {:ok, %{"todo" => local}} = Todos.create(%{"title" => "Delete during attach"})
    local_id = local["id"]
    owner = self()

    Application.put_env(:mcp, :todos_reconciliation_hook, fn
      :before_remote_identity_attach, %{"public_id" => public_id}
      when public_id == local_id ->
        Application.delete_env(:mcp, :todos_reconciliation_hook)
        assert {:ok, _} = Todos.delete(local["id"], "deleted during identity attach")

      _event, _row ->
        :ok
    end)

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical(local["uid"], "Remote copy")))

      method, url, _headers, _body when method in [:put, :delete] ->
        send(owner, {:unsafe_attach_write, method, url})
        resp(500, "must not happen")
    end)

    assert {:ok,
            %{
              "complete" => false,
              "concurrent_change_count" => 1,
              "pushed_count" => 0
            }} = Todos.sync_plan(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => tombstone}} = Todos.get(local["id"])
    assert tombstone["deleted_at"]
    assert tombstone["sync_state"] == "clean"
    assert tombstone["caldav"]["href"] == nil
    refute_received {:unsafe_attach_write, _, _}

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical(local["uid"], "Remote copy")))

      :delete, url, headers, _body ->
        send(owner, {:recovered_delete, url, headers})
        resp(204, "")

      :put, url, _headers, _body ->
        send(owner, {:unsafe_recovered_update, url})
        resp(500, "must not update")
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert_received {:recovered_delete, @base <> "personal/remote-1.ics", headers}
    assert {"if-match", "\"etag-1\""} in headers
    refute_received {:unsafe_recovered_update, _}
  end

  test "calendar URL remains authoritative when the provider display name changes" do
    href = @base <> "personal/rename-1.ics"
    insert_clean_remote!("rename-1", "Renamed calendar task", "Old name", href)

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml("Renamed"))

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())
    end)

    assert {:ok, %{"complete" => true, "tombstone_count" => 1}} =
             sync(%{"calendar" => @base <> "personal/"})

    assert {:ok, %{"todo" => deleted}} = Todos.get("rename-1")
    assert deleted["deleted_at"]
    assert deleted["deletion_reason"] == "remote_deleted"
  end

  test "partial sync does not masquerade as complete or remote-delete local data" do
    assert {:ok, %{"todo" => pending}} = Todos.create(%{"title" => "Do not push on partial"})
    owner = self()

    insert_clean_remote!(
      "survivor-1",
      "Local survives",
      "Personal",
      @base <> "personal/survivor-1.ics"
    )

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(503, "provider unavailable")

      :put, _url, _headers, _body ->
        send(owner, :unsafe_put)
        resp(500, "must not happen")
    end)

    assert {:ok, %{"complete" => false, "error" => msg}} = sync()
    assert msg =~ "partial"
    assert {:ok, %{"todo" => still_local}} = Todos.get("survivor-1")
    assert still_local["deleted_at"] == nil
    assert {:ok, %{"todo" => still_pending}} = Todos.get(pending["id"])
    assert still_pending["sync_state"] == "local_only"
    refute_received :unsafe_put
  end

  test "sync pushes local creates with If-None-Match and stores remote identity" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Push me"})
    owner = self()

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      :put, url, headers, body ->
        send(owner, {:put, url, headers, body})
        resp(201, "", [{"etag", "\"new\""}])

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert_received {:put, href, headers, body}
    assert {"if-none-match", "*"} in headers
    assert body =~ "BEGIN:VTODO"
    assert body =~ "SUMMARY:Push me"

    assert {:ok, %{"todo" => synced}} = Todos.get(todo["id"])
    assert synced["sync_state"] == "clean"
    assert synced["deleted_at"] == nil
    assert synced["caldav"]["href"] == href
    assert synced["caldav"]["etag"] == "\"new\""
  end

  test "a transient push failure preserves the pending local change for retry" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Retry me"})

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :put, _url, _headers, _body ->
        resp(503, "temporary outage")
    end)

    assert {:error, msg} = sync(%{"calendar" => "Personal"})
    assert msg =~ "503"
    assert {:ok, %{"todo" => pending}} = Todos.get(todo["id"])
    assert pending["title"] == "Retry me"
    assert pending["sync_state"] == "local_only"
    assert pending["sync_error"] =~ "503"

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :put, _url, _headers, _body ->
        resp(201, "", [{"etag", "\"retried\""}])
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => synced}} = Todos.get(todo["id"])
    assert synced["sync_state"] == "clean"
    assert synced["sync_error"] == nil
  end

  test "a remotely-created matching UID is attached and updated instead of duplicated" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Keep local title"})
    owner = self()

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, report_xml(remote_todo_ical(todo["uid"], "Stale remote title")))

      :put, url, headers, body ->
        send(owner, {:recovery_put, url, headers, body})
        resp(200, "", [{"etag", "\"recovered\""}])
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert_received {:recovery_put, href, headers, body}
    assert {"if-match", "\"etag-1\""} in headers
    refute {"if-none-match", "*"} in headers
    assert body =~ "SUMMARY:Keep local title"

    assert {:ok, %{"todos" => [synced]}} = Todos.list(%{"include_deleted" => true})
    assert synced["id"] == todo["id"]
    assert synced["caldav"]["href"] == href
    assert synced["caldav"]["etag"] == "\"recovered\""
    assert synced["caldav"]["calendar"] == "Personal"
    assert synced["caldav"]["calendar_url"] == @base <> "personal/"
    assert synced["sync_state"] == "clean"
  end

  test "dirty remote update conflict on HTTP 412 preserves the local row as conflict" do
    insert_clean_remote!(
      "conflict-update",
      "Original title",
      "Personal",
      @base <> "personal/conflict-update.ics"
    )

    assert {:ok, %{"todo" => dirty}} =
             Todos.update("conflict-update", %{"title" => "Locally edited"})

    assert dirty["sync_state"] == "dirty"

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :put, _url, _headers, _body ->
        resp(412, "precondition failed")
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 0, "conflict_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => conflicted}} = Todos.get("conflict-update")
    assert conflicted["title"] == "Locally edited"
    assert conflicted["sync_state"] == "conflict"
    assert conflicted["sync_error"] =~ "Remote VTODO changed"

    assert %{"conflict_count" => 1, "status" => "ok"} = last_sync_run()
  end

  test "dirty remote delete conflict on HTTP 412 preserves tombstone as conflict" do
    insert_clean_remote!(
      "conflict-delete",
      "Delete title",
      "Personal",
      @base <> "personal/conflict-delete.ics"
    )

    assert {:ok, %{"todo" => deleted}} = Todos.delete("conflict-delete", "done elsewhere")
    assert deleted["sync_state"] == "deleted"

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :delete, _url, _headers, _body ->
        resp(412, "precondition failed")
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 0, "conflict_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => conflicted}} = Todos.get("conflict-delete")
    assert conflicted["deleted_at"]
    assert conflicted["sync_state"] == "conflict"
    assert conflicted["sync_error"] =~ "Remote VTODO changed"

    assert %{"conflict_count" => 1, "status" => "ok"} = last_sync_run()
  end

  test "dirty remote update with missing ETag conflicts without unsafe provider write" do
    owner = self()
    href = @base <> "personal/missing-etag.ics"
    insert_clean_remote!("missing-etag", "Original title", "Personal", href, nil)

    assert {:ok, %{"todo" => dirty}} =
             Todos.update("missing-etag", %{"title" => "Missing etag edit"})

    assert dirty["sync_state"] == "dirty"

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :put, url, headers, _body ->
        send(owner, {:unsafe_missing_etag_write, url, headers})
        resp(500, "must not happen")
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 0, "conflict_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    refute_received {:unsafe_missing_etag_write, _, _}

    assert {:ok, %{"todo" => conflicted}} = Todos.get("missing-etag")
    assert conflicted["sync_state"] == "conflict"
    assert conflicted["sync_error"] =~ "Remote VTODO changed"

    assert %{"conflict_count" => 1, "status" => "ok"} = last_sync_run()
  end

  test "dirty remote delete with missing ETag conflicts without unsafe provider write" do
    owner = self()
    href = @base <> "personal/missing-delete-etag.ics"
    insert_clean_remote!("missing-delete-etag", "Delete without etag", "Personal", href, nil)

    assert {:ok, %{"todo" => deleted}} =
             Todos.delete("missing-delete-etag", "no longer needed")

    assert deleted["sync_state"] == "deleted"

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :delete, url, headers, _body ->
        send(owner, {:unsafe_missing_delete_etag_write, url, headers})
        resp(500, "must not happen")
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 0, "conflict_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    refute_received {:unsafe_missing_delete_etag_write, _, _}

    assert {:ok, %{"todo" => conflicted}} = Todos.get("missing-delete-etag")
    assert conflicted["deleted_at"]
    assert conflicted["sync_state"] == "conflict"
    assert conflicted["sync_error"] =~ "Remote VTODO changed"
    assert %{"conflict_count" => 1, "status" => "ok"} = last_sync_run()
  end

  test "a local edit during create keeps the row dirty and attaches the new remote identity" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Initial title"})

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :put, _url, _headers, _body ->
        assert {:ok, %{"todo" => edited}} =
                 Todos.update(todo["id"], %{"title" => "Edited during request"})

        assert edited["local_revision"] == 2
        resp(201, "", [{"etag", "\"created-before-edit\""}])
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => pending}} = Todos.get(todo["id"])
    assert pending["title"] == "Edited during request"
    assert pending["sync_state"] == "dirty"
    assert pending["caldav"]["href"]
    assert pending["caldav"]["etag"] == "\"created-before-edit\""
    assert pending["caldav"]["calendar_url"] == @base <> "personal/"
  end

  test "a local delete during create keeps a linked tombstone for the next sync" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Delete during create"})

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        resp(207, empty_report_xml())

      :put, _url, _headers, _body ->
        assert {:ok, %{"todo" => deleted}} = Todos.delete(todo["id"], "no longer needed")
        assert deleted["deleted_at"]
        resp(201, "", [{"etag", "\"created-before-delete\""}])
    end)

    assert {:ok, %{"complete" => true, "pushed_count" => 1}} =
             sync(%{"calendar" => "Personal"})

    assert {:ok, %{"todo" => tombstone}} = Todos.get(todo["id"])
    assert tombstone["deleted_at"]
    assert tombstone["sync_state"] == "deleted"
    assert tombstone["caldav"]["href"]
    assert tombstone["caldav"]["etag"] == "\"created-before-delete\""
  end

  test "concurrent sync calls serialize before provider reads and create only once" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Create once"})
    owner = self()
    state = start_supervised!({Agent, fn -> false end})
    supervisor = start_supervised!(Task.Supervisor)

    stub_caldav(fn
      "PROPFIND", _url, _headers, body ->
        send(owner, {:dav_request, self(), :propfind})

        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, _body ->
        send(owner, {:dav_request, self(), :report})

        if Agent.get(state, & &1) do
          resp(207, report_xml(remote_todo_ical(todo["uid"], "Create once")))
        else
          resp(207, empty_report_xml())
        end

      :put, _url, _headers, _body ->
        send(owner, {:put_started, self()})

        receive do
          :release_put -> :ok
        end

        Agent.update(state, fn _ -> true end)
        resp(201, "", [{"etag", "\"once\""}])
    end)

    first =
      Task.Supervisor.async_nolink(supervisor, fn ->
        sync(%{"calendar" => "Personal"})
      end)

    assert_receive {:put_started, first_pid}
    assert first_pid == first.pid

    :erlang.trace_pattern({:global, :trans, 2}, true, [:local])

    on_exit(fn ->
      :erlang.trace_pattern({:global, :trans, 2}, false, [:local])
    end)

    second =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(owner, {:second_ready, self()})

        receive do
          :start_sync -> sync(%{"calendar" => "Personal"})
        end
      end)

    second_pid = second.pid
    assert_receive {:second_ready, ^second_pid}
    assert :erlang.trace(second_pid, true, [:call]) == 1
    send(second_pid, :start_sync)

    assert_receive {:trace, ^second_pid, :call,
                    {:global, :trans, [{{Mcp.Todos, :sync}, ^second_pid}, sync_fun]}}

    assert is_function(sync_fun, 0)
    refute_receive {:dav_request, ^second_pid, _}, 100
    send(first.pid, :release_put)

    assert {:ok, %{"pushed_count" => 1}} = Task.await(first)
    assert {:ok, %{"pushed_count" => 0}} = Task.await(second)
    assert Agent.get(state, & &1)
  end

  @tag :tmp_dir
  test "sync-run completion targets the inserted row across a production-style pool", %{
    tmp_dir: tmp_dir
  } do
    instance = Module.concat(__MODULE__, ProductionPoolRepo)
    database = Path.join(tmp_dir, "todos-production-pool.db")

    start_supervised!(
      Supervisor.child_spec(
        {Repo,
         name: instance,
         database: database,
         pool: DBConnection.ConnectionPool,
         pool_size: 5,
         journal_mode: nil,
         log: false},
        id: instance
      )
    )

    previous_repo = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(instance)

    try do
      Todos.install_schema!()

      stub_caldav(fn "PROPFIND", _url, _headers, _body ->
        {:error, %Mint.TransportError{reason: :timeout}}
      end)

      for _attempt <- 1..20 do
        assert {:error, error} = Todos.sync_plan()
        assert error =~ "timeout"
      end

      assert %{rows: [[20, 20, 0]]} =
               Repo.query!("""
               SELECT COUNT(*) AS total,
                 SUM(CASE WHEN status = 'error' AND finished_at IS NOT NULL THEN 1 ELSE 0 END),
                 SUM(CASE WHEN status = 'running' THEN 1 ELSE 0 END)
               FROM todo_sync_runs
               """)
    after
      Repo.put_dynamic_repo(previous_repo)
    end
  end

  defp sync(opts \\ %{}), do: Todos.sync(opts)

  defp stub_caldav(fun), do: Application.put_env(:mcp, :caldav_request, fun)

  defp resp(status, body, headers \\ []),
    do: {:ok, %Finch.Response{status: status, body: body, headers: headers}}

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

  defp calendars_xml(name \\ "Personal") do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>/SOGo/dav/user/Calendar/personal/</d:href><d:propstat><d:prop>
        <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
        <d:displayname>#{name}</d:displayname>
        <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
      </d:prop></d:propstat></d:response>
    </d:multistatus>
    """
  end

  defp report_xml(ical) do
    ~s(<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:response>) <>
      ~s(<d:href>/SOGo/dav/user/Calendar/personal/remote-1.ics</d:href><d:propstat><d:prop>) <>
      ~s(<d:getetag>"etag-1"</d:getetag><c:calendar-data>) <>
      ical <>
      ~s(</c:calendar-data></d:prop></d:propstat></d:response></d:multistatus>)
  end

  defp empty_report_xml,
    do: ~s(<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"/>)

  defp remote_todo_ical(uid, title) do
    """
    BEGIN:VCALENDAR
    BEGIN:VTODO
    UID:#{uid}
    SUMMARY:#{title}
    STATUS:NEEDS-ACTION
    DUE:20260720T100000Z
    CATEGORIES:remote,home
    END:VTODO
    END:VCALENDAR
    """
  end

  defp insert_clean_remote!(id, title, calendar, href, etag \\ "etag") do
    calendar_url = calendar_url(href)

    Repo.query!(
      """
      INSERT INTO todos
        (public_id, uid, title, status, tags_json, sync_state, caldav_calendar,
         caldav_calendar_url, caldav_uid, caldav_href, caldav_etag)
      VALUES (?, ?, ?, 'open', '[]', 'clean', ?, ?, ?, ?, ?)
      """,
      [id, id, title, calendar, calendar_url, id, href, etag]
    )
  end

  defp last_sync_run do
    %{rows: [row], columns: columns} =
      Repo.query!("SELECT * FROM todo_sync_runs ORDER BY id DESC LIMIT 1")

    columns |> Enum.zip(row) |> Map.new()
  end

  defp calendar_url(href) do
    uri = URI.parse(href)
    URI.to_string(%{uri | path: Path.dirname(uri.path) <> "/", query: nil, fragment: nil})
  end
end
