defmodule McpWeb.Console.TriggersLiveTest do
  @moduledoc """
  Console triggers page: the seeded (disabled) lab-report rule renders, the
  structured forms build topic-aware filters for creation and editing,
  enable/disable, a test fire over the test-config echo action, fire history
  reveal, and delete.
  """
  # async: false — shared sandboxes + global app env.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import McpWeb.WebauthnSupport

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pids =
      for repo <- [
            Mcp.Repos.Triggers,
            Mcp.Repos.Oban,
            Mcp.Repos.Approvals,
            Mcp.Repos.Auth,
            Mcp.Repos.Email
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  defp create_rule(view, name) do
    stage_rule(view, name)
    approve_latest(view, "trigger.create")
  end

  defp stage_rule(view, name, overrides \\ %{}) do
    view
    |> element("#trigger-create")
    |> render_submit(%{
      "trigger" =>
        Map.merge(
          %{
            "name" => name,
            "event_topic" => "vault.document.classified",
            "action" => "echo",
            "payload_template" => "doc {{id}}: {{title}}",
            "filter_field_0" => "doctype",
            "filter_op_0" => "eq",
            "filter_value_0" => "lab_report",
            "filter_field_1" => "",
            "filter_field_2" => "",
            "once_per_subject" => "true",
            "cooldown_minutes" => "0"
          },
          overrides
        )
    })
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

  defp begin_inline_approval(view, row) do
    render_hook(view, "inline_approval_begin", %{"id" => row.id})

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

    {ceremony_nonce, challenge}
  end

  test "renders the seeded disabled lab-report rule", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/triggers")

    assert html =~ "lab-report-to-health"
    assert html =~ "disabled"
    assert html =~ "IF vault.document.classified AND doctype eq lab_report THEN prompt"
  end

  test "creates a trigger from the structured form", %{conn: conn} do
    {:ok, view, _} = live(conn, "/triggers")

    html = create_rule(view, "form-made")
    assert html =~ "form-made"
    assert html =~ "IF vault.document.classified AND doctype eq lab_report THEN echo"
  end

  test "enabled create opens an exact inline review and signed completion applies it", %{
    conn: conn
  } do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")

    html = stage_rule(view, "gated-rule", %{"payload_template" => "exact {{id}}"})

    assert html =~ "fresh passkey"
    refute Enum.any?(Mcp.Triggers.list(), &(&1["name"] == "gated-rule"))

    [row] = Mcp.Approvals.list_pending()
    assert row.tool == "trigger.create"

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#trigger-create-submit'][data-fallback-focus='#trigger-create-submit']"
           )

    assert has_element?(view, "#approval-review-#{row.id}", "Standing authority")
    assert has_element?(view, "#approval-review-#{row.id}", "exact {{id}}")

    assert Mcp.Approvals.resolved_payload(Mcp.Approvals.get(row.id))["trigger"][
             "payload_template"
           ] == "exact {{id}}"

    {ceremony_nonce, challenge} = begin_inline_approval(view, row)
    assertion = signed_assertion(challenge, passkey.raw_id, passkey.private_key, 2)

    render_hook(
      view,
      "inline_approval_complete",
      Map.merge(assertion, %{
        "request_id" => row.id,
        "ceremony_nonce" => ceremony_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert Enum.any?(Mcp.Triggers.list(), &(&1["name"] == "gated-rule"))
    refute has_element?(view, "#automation-approval-dialog")

    assert has_element?(
             view,
             ".tc-flash-info",
             ~s(Trigger "gated-rule" created and enabled.)
           )

    flash = view |> element(".tc-flash-info") |> render()
    refute flash =~ "exact {{id}}"
  end

  test "approve later preserves the row, repeat submit reopens it, and discard denies it", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/triggers")

    stage_rule(view, "defer-me")
    [row] = Mcp.Approvals.list_pending()
    assert has_element?(view, "#automation-approval-dialog")

    render_hook(view, "close_inline_approval", %{})

    refute has_element?(view, "#automation-approval-dialog")
    assert Mcp.Approvals.get(row.id).status == "pending"

    stage_rule(view, "defer-me")

    assert [%{id: pending_id}] = Mcp.Approvals.list_pending()
    assert pending_id == row.id
    assert has_element?(view, "#automation-approval-dialog")

    render_hook(view, "discard_inline_approval", %{"id" => row.id})

    assert Mcp.Approvals.get(row.id).status == "denied"
    refute has_element?(view, "#automation-approval-dialog")
    refute Enum.any?(Mcp.Triggers.list(), &(&1["name"] == "defer-me"))
    assert has_element?(view, ".tc-flash-info", "Trigger change discarded.")
  end

  test "a stale browser callback cannot alter a newer inline ceremony", %{conn: conn} do
    _passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")

    stage_rule(view, "first-request")
    [first] = Mcp.Approvals.list_pending()
    {first_nonce, _challenge} = begin_inline_approval(view, first)

    render_hook(view, "inline_approval_error", %{
      "request_id" => first.id,
      "ceremony_nonce" => first_nonce,
      "message" => "cancelled"
    })

    render_hook(view, "discard_inline_approval", %{"id" => first.id})
    assert Mcp.Approvals.get(first.id).status == "denied"

    stage_rule(view, "second-request")
    [second] = Mcp.Approvals.list_pending()
    {second_nonce, _challenge} = begin_inline_approval(view, second)

    render_hook(view, "inline_approval_error", %{
      "request_id" => first.id,
      "ceremony_nonce" => first_nonce,
      "message" => "late cancellation"
    })

    render_hook(view, "inline_approval_complete", %{
      "request_id" => first.id,
      "ceremony_nonce" => first_nonce
    })

    assert Mcp.Approvals.get(second.id).status == "pending"
    assert has_element?(view, "#automation-approval-dialog[aria-busy='true']")
    refute has_element?(view, "#automation-approval-error")

    render_hook(view, "inline_approval_error", %{
      "request_id" => second.id,
      "ceremony_nonce" => second_nonce,
      "message" => "cancelled"
    })

    assert has_element?(view, "#automation-approval-dialog[aria-busy='false']")
    assert has_element?(view, "#automation-approval-error", "cancelled")
  end

  test "edits an existing event trigger topic and refreshes topic-specific filters", %{conn: conn} do
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "retopic-me")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "retopic-me"))

    view
    |> element("#trigger-#{trigger["id"]} button", "edit")
    |> render_click()

    assert has_element?(
             view,
             "#edit-topic-#{trigger["id"]} option[value=\"vault.document.classified\"][selected]"
           )

    view
    |> element("#trigger-edit-#{trigger["id"]}")
    |> render_change(%{
      "trigger" => %{"event_topic" => "food.entry.analysis_completed"}
    })

    assert has_element?(
             view,
             "#edit-ff-0-#{trigger["id"]} option[value=\"status\"]"
           )

    refute has_element?(
             view,
             "#edit-ff-0-#{trigger["id"]} option[value=\"doctype\"]"
           )

    view
    |> element("#trigger-edit-#{trigger["id"]}")
    |> render_submit(%{
      "trigger" => %{
        "id" => to_string(trigger["id"]),
        "kind" => "event",
        "enabled" => "true",
        "name" => "retopic-me",
        "event_topic" => "food.entry.analysis_completed",
        "action" => "echo",
        "payload_template" => "entry {{entry_id}} {{status}}",
        "filter_field_0" => "status",
        "filter_op_0" => "eq",
        "filter_value_0" => "analyzed",
        "once_per_subject" => "true",
        "cooldown_minutes" => "0"
      }
    })

    html = approve_latest(view, "trigger.update")
    assert html =~ "IF food.entry.analysis_completed AND status eq analyzed THEN echo"

    updated = Enum.find(Mcp.Triggers.list(), &(&1["id"] == trigger["id"]))
    assert updated["event_topic"] == "food.entry.analysis_completed"
    assert updated["filters"] == [%{"field" => "status", "op" => "eq", "value" => "analyzed"}]
  end

  test "rejects a template referencing unknown fields", %{conn: conn} do
    {:ok, view, _} = live(conn, "/triggers")

    html =
      view
      |> element("#trigger-create")
      |> render_submit(%{
        "trigger" => %{
          "name" => "bad-template",
          "event_topic" => "vault.document.classified",
          "action" => "echo",
          "payload_template" => "{{body_text}}",
          "once_per_subject" => "false",
          "cooldown_minutes" => "0"
        }
      })

    assert html =~ "unknown fields"
  end

  test "toggles enable/disable through signed inline approvals", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "toggle-me")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "toggle-me"))
    assert trigger["enabled"]

    view
    |> element("#trigger-#{trigger["id"]} button", "disable")
    |> render_click()

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#trigger-toggle-#{trigger["id"]}']"
           )

    [disable] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "trigger.update"))
    refute Mcp.Approvals.resolved_payload(Mcp.Approvals.get(disable.id))["desired"]["enabled"]
    assert Enum.find(Mcp.Triggers.list(), &(&1["name"] == "toggle-me"))["enabled"]

    complete_inline_approval(view, disable, passkey, 2)

    assert Mcp.Approvals.get(disable.id).status == "executed"
    refute Enum.find(Mcp.Triggers.list(), &(&1["name"] == "toggle-me"))["enabled"]
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Trigger "toggle-me" disabled.))

    view
    |> element("#trigger-toggle-#{trigger["id"]}")
    |> render_click()

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#trigger-toggle-#{trigger["id"]}']"
           )

    [enable] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "trigger.update"))
    refute Enum.find(Mcp.Triggers.list(), &(&1["name"] == "toggle-me"))["enabled"]

    complete_inline_approval(view, enable, passkey, 3)

    assert Mcp.Approvals.get(enable.id).status == "executed"
    assert Enum.find(Mcp.Triggers.list(), &(&1["name"] == "toggle-me"))["enabled"]
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Trigger "toggle-me" enabled.))
  end

  test "editing a disabled trigger stays disabled through signed inline approval", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "disabled-edit")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "disabled-edit"))

    view |> element("#trigger-toggle-#{trigger["id"]}") |> render_click()
    approve_latest(view, "trigger.update")
    refute Enum.find(Mcp.Triggers.list(), &(&1["id"] == trigger["id"]))["enabled"]

    view |> element("#trigger-edit-button-#{trigger["id"]}") |> render_click()

    view
    |> element("#trigger-edit-#{trigger["id"]}")
    |> render_submit(%{"trigger" => %{"payload_template" => "disabled {{id}}"}})

    [row] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "trigger.update"))
    effect = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    refute effect["desired"]["enabled"]
    refute Enum.find(Mcp.Triggers.list(), &(&1["id"] == trigger["id"]))["enabled"]
    assert has_element?(view, "#automation-approval-dialog")

    complete_inline_approval(view, row, passkey, 2)

    updated = Enum.find(Mcp.Triggers.list(), &(&1["id"] == trigger["id"]))
    assert Mcp.Approvals.get(row.id).status == "executed"
    refute updated["enabled"]
    assert updated["payload_template"] == "disabled {{id}}"
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", ~s(Trigger "disabled-edit" updated.))
  end

  test "a newer Console mutation supersedes only the open modal, not its pending row", %{
    conn: conn
  } do
    _passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "supersede-me")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "supersede-me"))

    view |> element("#trigger-edit-button-#{trigger["id"]}") |> render_click()

    view
    |> element("#trigger-edit-#{trigger["id"]}")
    |> render_submit(%{"trigger" => %{"payload_template" => "pending edit {{id}}"}})

    [first] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "trigger.update"))
    {first_nonce, _challenge} = begin_inline_approval(view, first)

    view |> element("#trigger-toggle-#{trigger["id"]}") |> render_click()

    [second, retained_first] =
      Mcp.Approvals.list_pending()
      |> Enum.filter(&(&1.tool == "trigger.update"))
      |> Enum.sort_by(&(&1.id == first.id))

    assert retained_first.id == first.id
    refute second.id == first.id
    assert Mcp.Approvals.get(first.id).status == "pending"
    assert Mcp.Approvals.get(second.id).status == "pending"
    assert Enum.find(Mcp.Triggers.list(), &(&1["id"] == trigger["id"]))["enabled"]
    assert has_element?(view, "#approval-review-#{second.id}")
    refute has_element?(view, "#approval-review-#{first.id}")
    assert has_element?(view, "#automation-approval-dialog[aria-busy='false']")

    render_hook(view, "inline_approval_error", %{
      "request_id" => first.id,
      "ceremony_nonce" => first_nonce,
      "message" => "late cancellation"
    })

    assert Mcp.Approvals.get(second.id).status == "pending"
    refute has_element?(view, "#automation-approval-error")
  end

  test "test-fires over the echo action and shows the fire in history", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "fire-me")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "fire-me"))

    view
    |> element("#trigger-#{trigger["id"]} button", "test fire")
    |> render_click()

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#trigger-fire-now-#{trigger["id"]}'][data-fallback-focus='#new-trigger-name']"
           )

    [row] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "trigger.fire_now"))
    complete_inline_approval(view, row, passkey, 2)

    assert Mcp.Approvals.get(row.id).status == "executed"
    refute has_element?(view, "#automation-approval-dialog")

    assert has_element?(
             view,
             ".tc-flash-info",
             ~s(Trigger "fire-me" test fire finished: ok.)
           )

    html =
      view
      |> element("#trigger-#{trigger["id"]} button", "history")
      |> render_click()

    assert html =~ "test"
    assert html =~ "ok"
  end

  test "creates a condition rule from the structured form and shows its state", %{conn: conn} do
    {:ok, view, _} = live(conn, "/triggers")

    # switching the kind swaps the form controls
    html =
      view
      |> element("#trigger-create")
      |> render_change(%{"trigger" => %{"kind" => "condition"}})

    assert html =~ "new-trigger-metric"
    refute html =~ "new-trigger-topic"

    view
    |> element("#trigger-create")
    |> render_submit(%{
      "trigger" => %{
        "name" => "overdue-watch",
        "kind" => "condition",
        "metric" => "crm.overdue_count",
        "op" => "gte",
        "threshold" => "1",
        "poll_interval_minutes" => "30",
        "refire_after_hours" => "0",
        "action" => "echo",
        "payload_template" => "{{value}} overdue",
        "cooldown_minutes" => "0"
      }
    })

    html = approve_latest(view, "trigger.create")
    assert html =~ "IF crm.overdue_count gte 1 THEN echo · poll 30m"
    assert html =~ "armed"

    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "overdue-watch"))
    assert trigger["kind"] == "condition"

    # condition edit form offers comparator/threshold, not event filters
    html = view |> element("#trigger-#{trigger["id"]} button", "edit") |> render_click()
    assert html =~ "edit-threshold-#{trigger["id"]}"
    refute html =~ "edit-ff-0-#{trigger["id"]}"
  end

  test "deletes a trigger", %{conn: conn} do
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "delete-me")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "delete-me"))

    view
    |> element("#trigger-#{trigger["id"]} button", "delete")
    |> render_click()

    assert has_element?(
             view,
             "#automation-approval-dialog[data-return-focus='#trigger-delete-#{trigger["id"]}'][data-fallback-focus='#new-trigger-name']"
           )

    [row] = Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "trigger.delete"))
    complete_inline_approval(view, row, passkey, 2)

    assert Mcp.Approvals.get(row.id).status == "executed"
    refute has_element?(view, "#automation-approval-dialog")
    refute Enum.find(Mcp.Triggers.list(), &(&1["name"] == "delete-me"))
    assert has_element?(view, ".tc-flash-info", ~s(Trigger "delete-me" deleted.))
  end

  test "an MCP-origin pending trigger action does not open a Console modal", %{conn: conn} do
    {:ok, view, _} = live(conn, "/triggers")
    create_rule(view, "mcp-origin")
    trigger = Enum.find(Mcp.Triggers.list(), &(&1["name"] == "mcp-origin"))
    assert {:ok, effect} = Mcp.Triggers.prepare_existing_effect(trigger["id"])

    assert {:ok, row} =
             Mcp.Approvals.stage("trigger.delete", effect,
               connection_id: "mcp-test-client",
               principal: "mcp:test"
             )

    _ = :sys.get_state(view.pid)

    assert row.origin_connection_id == "mcp-test-client"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "delete approval review retains the deleted trigger identity and action", %{conn: conn} do
    assert {:ok, trigger} =
             Mcp.Triggers.create(%{
               name: "delete-review",
               kind: "event",
               event_topic: "vault.document.classified",
               filters: [],
               once_per_subject: false,
               action: "echo",
               payload_template: "doc {{id}}",
               cooldown_minutes: 0
             })

    assert {:ok, effect} = Mcp.Triggers.prepare_existing_effect(trigger["id"])
    assert {:ok, row} = Mcp.Approvals.stage("trigger.delete", effect)

    {:ok, view, _html} = live(conn, "/approvals")
    review = "#approval-review-#{row.id}"

    assert has_element?(view, review, "delete-review")
    assert has_element?(view, review, "echo · command · sha256:")
    assert has_element?(view, review, "deleted")
  end

  test "filter rows are dynamic: add/remove in the form, any count submits", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/triggers")

    # one row by default; two adds; removing a middle row keeps the others
    refute has_element?(view, "#new-ff-1")
    add = ~s(button[phx-click="add_filter"][phx-value-scope="new"])
    view |> element(add) |> render_click()
    view |> element(add) |> render_click()
    assert has_element?(view, "#new-ff-1")
    assert has_element?(view, "#new-ff-2")

    view
    |> element(~s(button[phx-click="remove_filter"][phx-value-scope="new"][phx-value-row="1"]))
    |> render_click()

    refute has_element?(view, "#new-ff-1")
    assert has_element?(view, "#new-ff-2")

    # the parser accepts however many rows the form carries (four here)
    view
    |> element("#trigger-create")
    |> render_submit(%{
      "trigger" => %{
        "name" => "four-filters",
        "kind" => "event",
        "event_topic" => "vault.document.classified",
        "action" => "echo",
        "payload_template" => "",
        "filter_field_0" => "doctype",
        "filter_op_0" => "eq",
        "filter_value_0" => "lab_report",
        "filter_field_1" => "language",
        "filter_op_1" => "eq",
        "filter_value_1" => "de",
        "filter_field_2" => "correspondent",
        "filter_op_2" => "contains",
        "filter_value_2" => "Example",
        "filter_field_3" => "page_count",
        "filter_op_3" => "gte",
        "filter_value_3" => "2"
      }
    })

    html = approve_latest(view, "trigger.create")

    assert html =~
             "doctype eq lab_report AND language eq de AND correspondent contains Example AND page_count gte 2"
  end
end
