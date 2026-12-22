defmodule McpWeb.Console.TasksLiveTest do
  # async: false — mutates global app env (lethe endpoint) and shared sandboxes.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import McpWeb.WebauthnSupport

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pids =
      for repo <- [
            Mcp.Repos.Cron,
            Mcp.Repos.Approvals,
            Mcp.Repos.Auth,
            Mcp.Repos.Oban,
            Mcp.Repos.Email
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  defp put_lethe do
    Application.put_env(:mcp, :lethe_api_url, "http://lethe.test:1373")
    Application.put_env(:mcp, :lethe_api_token, "tok")

    on_exit(fn ->
      Application.delete_env(:mcp, :lethe_api_url)
      Application.delete_env(:mcp, :lethe_api_token)
    end)
  end

  defp create_brief(view) do
    view
    |> element("#task-create")
    |> render_submit(%{
      "job" => %{
        "name" => "brief",
        "action" => "echo",
        "payload" => "hello world",
        "kind" => "cron",
        "cron_minute" => "0",
        "cron_hour" => "8",
        "cron_dom" => "*",
        "cron_month" => "*",
        "cron_dow" => "*",
        "timezone" => "Europe/Berlin",
        "agent" => ""
      }
    })

    approve_latest(view, "cron.schedule_create")
  end

  defp approve_latest(view, tool) do
    summary = Enum.find(Mcp.Approvals.list_pending(), &(&1.tool == tool))
    row = Mcp.Approvals.get(summary.id)

    row
    |> Ecto.Changeset.change(status: "approved")
    |> Mcp.Repos.Approvals.update!()

    assert {:ok, _outcome} =
             Mcp.Approvals.execute(row.id, fn payload ->
               Mcp.Approvals.Executor.run(tool, payload)
             end)

    send(view.pid, {:resolved, row.id |> Mcp.Approvals.get() |> Mcp.Approvals.summary()})
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp complete_inline_approval(view, row, passkey, sign_count) do
    view |> element("#automation-approval-confirm") |> render_click()

    assert_push_event(view, "inline-approval-webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    assert request_id == row.id

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    assertion =
      signed_assertion(challenge, passkey.raw_id, passkey.private_key, sign_count)

    render_hook(
      view,
      "inline_approval_complete",
      Map.merge(assertion, %{
        "request_id" => request_id,
        "ceremony_nonce" => ceremony_nonce
      })
    )
  end

  defp switch_create_to_once(view) do
    view |> element("#task-create") |> render_change(%{"job" => %{"kind" => "once"}})
  end

  defp enabled_task_params(name, payload) do
    %{
      "name" => name,
      "action" => "echo",
      "payload" => payload,
      "kind" => "cron",
      "cron_minute" => "0",
      "cron_hour" => "8",
      "cron_dom" => "*",
      "cron_month" => "*",
      "cron_dow" => "*",
      "timezone" => "Europe/Berlin",
      "agent" => "console"
    }
  end

  test "renders the empty state and flags the missing lethe endpoint", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/tasks")

    assert html =~ "no scheduled tasks yet"
    assert html =~ "prompt action unavailable"
    # the test-config echo action is offered in the create form
    assert html =~ "echo · command"
    assert html =~ ~s(id="task-create")
  end

  test "offers the prompt action once the lethe endpoint is configured", %{conn: conn} do
    put_lethe()
    {:ok, _view, html} = live(conn, "/tasks")

    refute html =~ "prompt action unavailable"
    assert html =~ "prompt · agent"
  end

  test "create renders a card with schedule, default agent, and payload", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")

    html = create_brief(view)

    assert html =~ "brief"
    assert html =~ "console/"
    assert html =~ "0 8 * * * · Europe/Berlin"
    # the payload/prompt is collapsed by default (density) — the toggle shows it
    refute html =~ "hello world"
    html = view |> element(~s(button[phx-click="payload"])) |> render_click()
    assert html =~ "hello world"
    assert has_element?(view, ~s(.tc-card[data-enabled="true"]))
  end

  test "create stages the exact task and does not mutate before passkey approval", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")

    html =
      view
      |> element("#task-create")
      |> render_submit(%{
        "job" => %{
          "name" => "gated",
          "action" => "echo",
          "payload" => "exact payload",
          "kind" => "cron",
          "cron_minute" => "0",
          "cron_hour" => "8",
          "cron_dom" => "*",
          "cron_month" => "*",
          "cron_dow" => "*",
          "agent" => "console"
        }
      })

    assert html =~ "fresh passkey"
    assert is_nil(Mcp.Cron.get_job("console", "gated"))

    [row] = Mcp.Approvals.list_pending()
    assert row.tool == "cron.schedule_create"

    assert Mcp.Approvals.resolved_payload(Mcp.Approvals.get(row.id))["job"]["payload"] ==
             "exact payload"

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#task-create-submit"])
           )
  end

  test "enabled create executes only after a genuinely signed inline passkey assertion", %{
    conn: conn
  } do
    %{raw_id: raw_id, private_key: private_key} = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/tasks")

    view
    |> element("#task-create")
    |> render_submit(%{"job" => enabled_task_params("signed-create", "signed secret payload")})

    [row] = Mcp.Approvals.list_pending()
    assert row.tool == "cron.schedule_create"
    assert is_nil(Mcp.Cron.get_job("console", "signed-create"))
    assert has_element?(view, "#automation-approval-dialog")

    view |> element("#automation-approval-confirm") |> render_click()

    assert_push_event(view, "inline-approval-webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    assert request_id == row.id

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    assertion = signed_assertion(challenge, raw_id, private_key, 2)

    html =
      render_hook(
        view,
        "inline_approval_complete",
        Map.merge(assertion, %{
          "request_id" => request_id,
          "ceremony_nonce" => ceremony_nonce
        })
      )

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert Mcp.Cron.get_job("console", "signed-create")["enabled"] == 1
    refute has_element?(view, "#automation-approval-dialog")

    assert has_element?(
             view,
             ".tc-flash-info",
             ~s(Task "signed-create" created and enabled.)
           )

    refute html =~ "signed secret payload"
  end

  test "approve later keeps one exact row and discard closes it without applying", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    params = enabled_task_params("later-task", "not yet")

    view |> element("#task-create") |> render_submit(%{"job" => params})
    [row] = Mcp.Approvals.list_pending()

    view |> element("#automation-approval-later") |> render_click()

    refute has_element?(view, "#automation-approval-dialog")
    assert Mcp.Approvals.get(row.id).status == "pending"
    assert is_nil(Mcp.Cron.get_job("console", "later-task"))

    view |> element("#task-create") |> render_submit(%{"job" => params})

    assert [%{id: row_id}] = Mcp.Approvals.list_pending()
    assert row_id == row.id
    assert has_element?(view, "#automation-approval-dialog")

    html = view |> element("#automation-approval-cancel") |> render_click()

    assert Mcp.Approvals.get(row.id).status == "denied"
    assert is_nil(Mcp.Cron.get_job("console", "later-task"))
    refute has_element?(view, "#automation-approval-dialog")
    assert html =~ "Task change discarded."
  end

  test "a timed-out passkey ceremony unlocks the modal and rejects its late callback", %{
    conn: conn
  } do
    _passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/tasks")

    view
    |> element("#task-create")
    |> render_submit(%{"job" => enabled_task_params("timeout-task", "pending")})

    [row] = Mcp.Approvals.list_pending()
    render_hook(view, "inline_approval_begin", %{"id" => row.id})

    assert_push_event(view, "inline-approval-webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce
    })

    send(view.pid, {:inline_approval_timeout, request_id, ceremony_nonce})
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#automation-approval-dialog[aria-busy='false']")
    assert has_element?(view, "#automation-approval-error", "Passkey timed out")
    assert Mcp.Approvals.get(row.id).status == "pending"

    render_hook(view, "inline_approval_error", %{
      "request_id" => request_id,
      "ceremony_nonce" => ceremony_nonce,
      "message" => "late browser cancellation"
    })

    assert has_element?(view, "#automation-approval-error", "Passkey timed out")
    refute has_element?(view, "#automation-approval-error", "late browser cancellation")
  end

  test "a callback that loses an approval race reports neutral cross-tab resolution", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/tasks")

    view
    |> element("#task-create")
    |> render_submit(%{"job" => enabled_task_params("race-task", "pending")})

    [row] = Mcp.Approvals.list_pending()
    render_hook(view, "inline_approval_begin", %{"id" => row.id})

    assert_push_event(view, "inline-approval-webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    client_data =
      Jason.encode!(%{
        type: "webauthn.get",
        challenge: encoded_challenge,
        origin: Mcp.Webauthn.origin()
      })

    assert {:ok, _row} =
             Mcp.Approvals.confirm(row.id, %{
               credential_id: "other-console-tab",
               client_data_json: client_data
             })

    render_hook(view, "inline_approval_complete", %{
      "request_id" => request_id,
      "ceremony_nonce" => ceremony_nonce
    })

    assert Mcp.Approvals.get(row.id).status == "approved"
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", "resolved elsewhere")
    refute has_element?(view, ".tc-flash-error", "Nothing was applied")
  end

  test "a resolution in another Console view closes the local dialog and reloads", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")

    view
    |> element("#task-create")
    |> render_submit(%{"job" => enabled_task_params("other-view", "pending bytes")})

    [row] = Mcp.Approvals.list_pending()
    assert has_element?(view, "#automation-approval-dialog")

    assert {:ok, _row} = Mcp.Approvals.deny(row.id, principal: "console:other-view")
    _ = :sys.get_state(view.pid)

    refute has_element?(view, "#automation-approval-dialog")
    assert is_nil(Mcp.Cron.get_job("console", "other-view"))

    assert has_element?(
             view,
             ".tc-flash-info",
             "Task approval closed elsewhere. Nothing changed."
           )
  end

  test "a one-shot without a date is rejected", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    switch_create_to_once(view)

    html =
      view
      |> element("#task-create")
      |> render_submit(%{
        "job" => %{"name" => "late", "action" => "echo", "kind" => "once", "run_at_local" => ""}
      })

    assert html =~ "Pick a date and time"
  end

  test "creates a one-shot from the datetime picker, timezone-converted", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    switch_create_to_once(view)

    view
    |> element("#task-create")
    |> render_submit(%{
      "job" => %{
        "name" => "once-task",
        "action" => "echo",
        "kind" => "once",
        "run_at_local" => "2099-07-01T10:00",
        "timezone" => "Europe/Berlin"
      }
    })

    html = approve_latest(view, "cron.schedule_create")

    # 10:00 Berlin summer time (CEST, UTC+2) = 08:00 UTC
    assert html =~ "once at 2099-07-01T08:00:00Z"
  end

  test "an ambiguous DST wall time resolves to the earlier instant", %{conn: conn} do
    year = Date.utc_today().year + 1

    {wall_time, earlier} =
      Date.range(Date.new!(year, 10, 1), Date.new!(year, 10, 31))
      |> Enum.find_value(fn date ->
        wall_time = NaiveDateTime.new!(date, ~T[02:30:00])

        case DateTime.from_naive(wall_time, "Europe/Berlin") do
          {:ambiguous, earlier, _later} -> {wall_time, earlier}
          _ -> nil
        end
      end)

    {:ok, view, _html} = live(conn, "/tasks")
    switch_create_to_once(view)

    view
    |> element("#task-create")
    |> render_submit(%{
      "job" => %{
        "name" => "dst-task",
        "action" => "echo",
        "kind" => "once",
        "run_at_local" => Calendar.strftime(wall_time, "%Y-%m-%dT%H:%M"),
        "timezone" => "Europe/Berlin"
      }
    })

    html = approve_latest(view, "cron.schedule_create")

    # Keep the scheduling fixture in the future and let the timezone database
    # supply the ambiguous instants, rather than freezing an expiring date.
    expected = earlier |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
    assert html =~ "once at #{expected}"
  end

  test "timezone fields offer the common-zone datalist", %{conn: conn} do
    {:ok, view, html} = live(conn, "/tasks")

    assert has_element?(view, "datalist#tz-options")
    assert html =~ ~s(value="Europe/Berlin")
    assert html =~ ~s(list="tz-options")
  end

  test "toggle disables and re-enables a task through signed inline approvals", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)
    job_id = Mcp.Cron.get_job("console", "brief")["id"]
    assert has_element?(view, "#task-toggle-#{job_id}[phx-click='toggle']")

    view
    |> element(~s(button[phx-click="toggle"][phx-value-name="brief"]))
    |> render_click()

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#task-toggle-#{job_id}"])
           )

    [disable] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_update"))

    assert Mcp.Approvals.resolved_payload(Mcp.Approvals.get(disable.id))["desired"]["enabled"] ==
             0

    assert Mcp.Cron.get_job("console", "brief")["enabled"] == 1

    complete_inline_approval(view, disable, passkey, 2)

    assert Mcp.Approvals.get(disable.id).status == "executed"
    assert Mcp.Cron.get_job("console", "brief")["enabled"] == 0
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Task "brief" disabled.))

    view
    |> element(~s(button[phx-click="toggle"][phx-value-name="brief"]))
    |> render_click()

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#task-toggle-#{job_id}"])
           )

    [enable] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_update"))
    assert Mcp.Cron.get_job("console", "brief")["enabled"] == 0

    complete_inline_approval(view, enable, passkey, 3)

    assert Mcp.Approvals.get(enable.id).status == "executed"
    assert Mcp.Cron.get_job("console", "brief")["enabled"] == 1
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Task "brief" enabled.))
  end

  test "run-now stages the exact current definition before executing", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)
    job_id = Mcp.Cron.get_job("console", "brief")["id"]

    view |> element(~s(button[phx-click="run_now"])) |> render_click()

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#task-run-now-#{job_id}'][data-fallback-focus='#new-name']"
           )

    assert Mcp.Cron.recent_runs(Mcp.Cron.get_job("console", "brief")["id"], 20) == []
    [row] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_run_now"))
    effect = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    complete_inline_approval(view, row, passkey, 2)

    assert Mcp.Approvals.get(row.id).status == "executed"
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Task "brief" approved and queued.))
    assert Mcp.Cron.recent_runs(Mcp.Cron.get_job("console", "brief")["id"], 20) == []

    assert :ok =
             Mcp.Cron.RunJob.perform(%Oban.Job{
               args: Map.take(effect, ["job_id", "expected"])
             })

    assert [%{"status" => "ok"}] =
             Mcp.Cron.recent_runs(Mcp.Cron.get_job("console", "brief")["id"], 20)
  end

  test "approve later and repeated run-now reuse the same inline approval", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    view |> element(~s(button[phx-click="run_now"])) |> render_click()
    [first] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_run_now"))

    view |> element("#automation-approval-later") |> render_click()
    refute has_element?(view, "#automation-approval-dialog")
    assert Mcp.Approvals.get(first.id).status == "pending"

    view |> element(~s(button[phx-click="run_now"])) |> render_click()

    assert [%{id: id}] =
             Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_run_now"))

    assert id == first.id
    assert has_element?(view, "#automation-approval-dialog")
  end

  test "edit updates the payload", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)
    job_id = Mcp.Cron.get_job("console", "brief")["id"]

    view |> element(~s(button[phx-click="edit"])) |> render_click()

    # everything else (agent/name hidden fields, kind, cron selects, timezone)
    # rides on the form's rendered values — only the payload is overridden
    view
    |> element(~s(form[id^="task-edit-"]))
    |> render_submit(%{"job" => %{"payload" => "updated prompt"}})

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#task-edit-open-#{job_id}"][data-fallback-focus="#task-create-submit"])
           )

    approve_latest(view, "cron.schedule_update")
    assert has_element?(view, ~s(button[phx-click="payload"]))

    html = view |> element(~s(button[phx-click="payload"])) |> render_click()
    assert html =~ "updated prompt"
    refute html =~ "hello world"
  end

  test "delete removes the task", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)
    job_id = Mcp.Cron.get_job("console", "brief")["id"]

    view
    |> element(~s(button[phx-click="delete"][phx-value-name="brief"]))
    |> render_click()

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#task-delete-#{job_id}'][data-fallback-focus='#new-name']"
           )

    [row] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_delete"))
    complete_inline_approval(view, row, passkey, 2)

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert is_nil(Mcp.Cron.get_job("console", "brief"))
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Task "brief" deleted.))
    assert has_element?(view, ".tc-empty", "no scheduled tasks yet")
  end

  test "editing a disabled task opens the inline approval without enabling it", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    view
    |> element(~s(button[phx-click="toggle"][phx-value-name="brief"]))
    |> render_click()

    approve_latest(view, "cron.schedule_update")
    assert has_element?(view, ~s(.tc-card[data-enabled="false"]))

    view |> element(~s(button[phx-click="edit"])) |> render_click()

    view
    |> element(~s(form[id^="task-edit-"]))
    |> render_submit(%{"job" => %{"payload" => "disabled update"}})

    assert has_element?(view, "#automation-approval-dialog")
    [row] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "cron.schedule_update"))
    effect = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
    assert effect["desired"]["enabled"] == 0

    complete_inline_approval(view, row, passkey, 2)

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert Mcp.Cron.get_job("console", "brief")["enabled"] == 0
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Task "brief" updated.))
  end

  test "an MCP-origin pending task action does not open a Console modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)
    assert {:ok, effect} = Mcp.Cron.prepare_existing_effect("console", "brief")

    assert {:ok, row} =
             Mcp.Approvals.stage("cron.schedule_delete", effect,
               connection_id: "mcp-test-client",
               principal: "mcp:test"
             )

    _ = :sys.get_state(view.pid)

    assert row.origin_connection_id == "mcp-test-client"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "the tasks page carries the sidebar nav entry", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/tasks")
    # active nav item renders as [6]tasks (a div, not a link, when active);
    # settings sits in the utility area on key s
    assert html =~ "[6]</span>tasks"
    assert html =~ "[s]</span>settings"
  end

  test "the stat strip reflects the task set", %{conn: conn} do
    {:ok, view, html} = live(conn, "/tasks")
    assert html =~ "TASKS"
    assert html =~ "NEXT_RUN"

    html = create_brief(view)
    # NEXT_RUN carries the upcoming task's name as its sub-line
    assert html =~ "› brief"
  end

  test "rejects a duplicate task name for the same agent", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    html =
      view
      |> element("#task-create")
      |> render_submit(%{
        "job" => %{
          "name" => "brief",
          "action" => "echo",
          "payload" => "hello world",
          "kind" => "cron",
          "cron_minute" => "0",
          "cron_hour" => "8",
          "cron_dom" => "*",
          "cron_month" => "*",
          "cron_dow" => "*",
          "timezone" => "Europe/Berlin",
          "agent" => ""
        }
      })

    assert html =~ "already exists"
  end

  test "rejects a one-shot in the past", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    switch_create_to_once(view)

    html =
      view
      |> element("#task-create")
      |> render_submit(%{
        "job" => %{
          "name" => "late",
          "action" => "echo",
          "kind" => "once",
          "run_at_local" => "2020-01-01T08:00",
          "timezone" => "UTC"
        }
      })

    assert html =~ "must be in the future"
  end

  test "edit can switch a recurring task to a one-shot", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    view |> element(~s(button[phx-click="edit"])) |> render_click()
    # the kind select swaps the cron dropdowns for the datetime picker
    view |> element(~s(form[id^="task-edit-"])) |> render_change(%{"job" => %{"kind" => "once"}})

    view
    |> element(~s(form[id^="task-edit-"]))
    |> render_submit(%{
      "job" => %{
        "kind" => "once",
        "run_at_local" => "2099-01-01T09:00",
        "timezone" => "Europe/Berlin",
        "payload" => "hello world"
      }
    })

    html = approve_latest(view, "cron.schedule_update")
    # 09:00 Berlin winter time (CET, UTC+1) = 08:00 UTC
    assert html =~ "once at 2099-01-01T08:00:00Z"
  end

  test "an error on edit keeps the form open", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    view |> element(~s(button[phx-click="edit"])) |> render_click()
    view |> element(~s(form[id^="task-edit-"])) |> render_change(%{"job" => %{"kind" => "once"}})

    html =
      view
      |> element(~s(form[id^="task-edit-"]))
      |> render_submit(%{
        "job" => %{"kind" => "once", "run_at_local" => "2020-01-01T08:00"}
      })

    assert html =~ "must be in the future"
    # still editing — the form was not dismissed on error
    assert has_element?(view, ~s(form[id^="task-edit-"]))
  end

  test "cancel_edit restores the card view", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    view |> element(~s(button[phx-click="edit"])) |> render_click()
    assert has_element?(view, ~s(form[id^="task-edit-"]))

    view |> element(~s(button[phx-click="cancel_edit"])) |> render_click()
    refute has_element?(view, ~s(form[id^="task-edit-"]))
  end

  test "run-now is not offered on a disabled task", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)
    assert has_element?(view, ~s(button[phx-click="run_now"]))

    view
    |> element(~s(button[phx-click="toggle"][phx-value-name="brief"]))
    |> render_click()

    approve_latest(view, "cron.schedule_update")
    refute has_element?(view, ~s(button[phx-click="run_now"]))
  end

  test "history reveals recorded runs with their outcome", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")
    create_brief(view)

    # record a real run out of band (echo action → ok, detail = payload)
    assert {:ok, %{"last_status" => "ok"}} = Mcp.Cron.run_now("console", "brief")

    html = view |> element(~s(button[phx-click="history"])) |> render_click()
    job_id = Mcp.Cron.get_job("console", "brief")["id"]
    assert has_element?(view, "#task-history-#{job_id}")
    assert html =~ "hello world"

    # toggling again hides the region
    view |> element(~s(button[phx-click="history"])) |> render_click()
    refute has_element?(view, "#task-history-#{job_id}")
  end

  test "payload content is HTML-escaped", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tasks")

    view
    |> element("#task-create")
    |> render_submit(%{
      "job" => %{
        "name" => "xss",
        "action" => "echo",
        "payload" => "<script>alert(1)</script>",
        "cron" => "0 8 * * *"
      }
    })

    html = approve_latest(view, "cron.schedule_create")
    refute html =~ "<script>alert(1)</script>"

    html = view |> element(~s(button[phx-click="payload"])) |> render_click()
    refute html =~ "<script>alert(1)</script>"
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
  end

  test "approval review exposes concise identity, definitions, payload, and standing authority",
       %{conn: conn} do
    assert {:ok, effect} =
             Mcp.Cron.prepare_create_effect(%{
               "agent" => "console",
               "name" => "review-me",
               "action" => "echo",
               "payload" => "reviewed bytes",
               "cron" => "0 8 * * *",
               "timezone" => "UTC"
             })

    assert {:ok, _row} =
             Mcp.Approvals.stage("cron.schedule_create", effect,
               connection_id: "console",
               principal: "console:owner"
             )

    {:ok, view, html} = live(conn, "/approvals")

    assert has_element?(view, "#approvals")
    assert html =~ "Create task enabled"
    assert html =~ "review-me"
    assert html =~ "console"
    assert html =~ "after definition"
    assert html =~ "reviewed bytes"
    assert html =~ "command"
    assert html =~ "sha256:"
    assert html =~ "Standing authority"
    assert html =~ "without another passkey"
  end

  test "approval review reads final expected/desired/targets schemas for existing schedules",
       %{conn: conn} do
    assert {:ok, _job} =
             Mcp.Cron.create_job(%{
               "agent" => "console",
               "name" => "schema-review",
               "action" => "echo",
               "payload" => "before bytes",
               "cron" => "0 8 * * *"
             })

    assert {:ok, update_effect} =
             Mcp.Cron.prepare_update_effect("console", "schema-review", %{
               "payload" => "after bytes"
             })

    assert {:ok, delete_effect} = Mcp.Cron.prepare_existing_effect("console", "schema-review")
    assert {:ok, run_effect} = Mcp.Cron.prepare_run_now_effect("console", "schema-review")

    for {tool, effect} <- [
          {"cron.schedule_update", update_effect},
          {"cron.schedule_delete", delete_effect},
          {"cron.schedule_run_now", run_effect}
        ] do
      assert {:ok, _row} = Mcp.Approvals.stage(tool, effect)
    end

    {:ok, _view, html} = live(conn, "/approvals")

    assert html =~ "schema-review"
    assert html =~ "before definition"
    assert html =~ "after definition"
    assert html =~ "before bytes"
    assert html =~ "after bytes"
    assert html =~ "sha256:"
    assert html =~ "exact delegated-policy targets"
    assert html =~ "mcp-automation-target:v1:cron-schedule:sha256:"
  end

  test "delete approval review retains the deleted schedule identity and action", %{conn: conn} do
    assert {:ok, _job} =
             Mcp.Cron.create_job(%{
               "agent" => "console",
               "name" => "delete-review",
               "action" => "echo",
               "payload" => "review before deletion",
               "cron" => "0 8 * * *"
             })

    assert {:ok, effect} = Mcp.Cron.prepare_existing_effect("console", "delete-review")
    assert {:ok, row} = Mcp.Approvals.stage("cron.schedule_delete", effect)

    {:ok, view, _html} = live(conn, "/approvals")
    review = "#approval-review-#{row.id}"

    assert has_element?(view, review, "delete-review")
    assert has_element?(view, review, "Delete task")
    assert has_element?(view, review, "echo · command · sha256:")
    assert has_element?(view, review, "deleted")
  end

  test "approval review shows the exact rendered immediate-fire payload", %{conn: conn} do
    effect = %{
      "targets" => ["trigger:id:42", "action:echo:command:test-fingerprint"],
      "expected" => %{
        "id" => 42,
        "name" => "fire-review",
        "kind" => "event",
        "enabled" => true,
        "action" => "echo",
        "action_kind" => "command",
        "action_fingerprint" => "test-fingerprint",
        "payload_template" => "template {{id}}"
      },
      "fire" => %{
        "action" => "echo",
        "rendered" => "exact rendered bytes",
        "snapshot" => %{"id" => "test"},
        "subject" => "test"
      }
    }

    assert {:ok, _row} = Mcp.Approvals.stage("trigger.fire_now", effect)
    {:ok, _view, html} = live(conn, "/approvals")

    assert html =~ "exact rendered payload"
    assert html =~ "exact rendered bytes"
    assert html =~ "trigger:id:42"
    assert html =~ "sha256:test-fingerprint"
  end
end
