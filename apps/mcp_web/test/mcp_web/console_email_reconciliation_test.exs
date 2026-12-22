defmodule McpWeb.Console.EmailReconciliationTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import McpWeb.WebauthnSupport

  alias Mcp.Email.{SendClaim, SentMessage}
  alias Mcp.Repos.Approvals, as: ApprovalsRepo
  alias Mcp.Repos.Email, as: EmailRepo

  @endpoint McpWeb.ConsoleEndpoint
  @client_request_id "ui-unknown-send-1"
  @message_id "<ui-unknown-send-1@example.com>"

  setup do
    email_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(EmailRepo, shared: true)
    approvals_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(ApprovalsRepo, shared: true)
    auth_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)

    previous_mailbox = Application.fetch_env(:mcp, :email_sent_mailbox)
    previous_checker = Application.fetch_env(:mcp, :email_sent_evidence_checker)
    previous_review_hold = Application.fetch_env(:mcp, :approvals_min_human_seconds)

    Application.put_env(:mcp, :email_sent_mailbox, "Sent")
    Application.put_env(:mcp, :approvals_min_human_seconds, 0)

    on_exit(fn ->
      restore_env(:email_sent_mailbox, previous_mailbox)
      restore_env(:email_sent_evidence_checker, previous_checker)
      restore_env(:approvals_min_human_seconds, previous_review_hold)
      Ecto.Adapters.SQL.Sandbox.stop_owner(email_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(approvals_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(auth_owner)
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "lists privacy-safe uncertain-send metadata and never offers a resend", %{conn: conn} do
    insert_claim()

    {:ok, view, _html} = live(conn, "/data-sources/email")
    row = unknown_send_row()

    assert has_element?(view, "#unknown-email-delivery", "email delivery exceptions")
    assert has_element?(view, row, "Quarterly report")
    assert has_element?(view, row, "owner@example.com")
    assert has_element?(view, row, "copy@trusted.example")
    assert has_element?(view, row, @message_id)
    assert has_element?(view, "#{row} button", "check Sent")
    assert has_element?(view, "#{row} button", "record delivered")
    assert has_element?(view, "#{row} button", "record not delivered")
    refute has_element?(view, row, "sensitive message body")
    refute has_element?(view, "#{row} button", "resend")

    assert has_element?(
             view,
             "#unknown-email-delivery-guidance",
             "does not prove non-delivery"
           )

    {:ok, approvals, _html} = live(conn, "/approvals")
    refute has_element?(approvals, "#unknown-email-delivery")
  end

  test "reports older unresolved claims beyond the bounded newest page", %{conn: conn} do
    for index <- 1..101 do
      insert_claim(
        client_request_id: "ui-unknown-send-#{index}",
        message_id: "<ui-unknown-send-#{index}@example.com>",
        claimed_at: 1_753_800_000 + index
      )
    end

    {:ok, view, _html} = live(conn, "/data-sources/email")

    assert has_element?(
             view,
             "#unknown-email-delivery-truncated",
             "Showing the newest 100 of 101 messages"
           )

    assert has_element?(
             view,
             "#unknown-email-delivery-truncated",
             "Resolve shown exceptions to reveal older ones"
           )

    visible_rows =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#unknown-email-delivery-list article[data-client-request-id]")

    assert Enum.count(visible_rows) == 100
  end

  test "a missing Sent folder is actionable and leaves the claim unresolved", %{conn: conn} do
    insert_claim()
    Application.delete_env(:mcp, :email_sent_mailbox)

    {:ok, view, _html} = live(conn, "/data-sources/email")
    render_click(element(view, unknown_send_action("check_unknown_send")))
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='alert']",
             "Configure the exact Sent folder"
           )

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='alert'] a[href='/settings#set-email-sent_mailbox']",
             "Console Settings"
           )

    refute has_element?(view, ".tc-flash-error")
    assert EmailRepo.get(SendClaim, @client_request_id)
    assert EmailRepo.aggregate(SentMessage, :count, :id) == 0
  end

  test "a missing exact Message-ID match is explicitly unproven", %{conn: conn} do
    insert_claim()

    Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
      {:ok, []}
    end)

    {:ok, view, _html} = live(conn, "/data-sources/email")
    render_click(element(view, unknown_send_action("check_unknown_send")))
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='status']",
             "Delivery remains unknown"
           )

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='status']",
             "not evidence of non-delivery"
           )

    assert EmailRepo.get(SendClaim, @client_request_id)
    assert EmailRepo.aggregate(SentMessage, :count, :id) == 0
  end

  test "other Sent-check failures remain generic and privacy-safe", %{conn: conn} do
    insert_claim()

    Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
      {:error, {:transport_failure, "private-imap-host.example"}}
    end)

    {:ok, view, _html} = live(conn, "/data-sources/email")
    render_click(element(view, unknown_send_action("check_unknown_send")))
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='alert']",
             "Sent evidence is unavailable"
           )

    refute has_element?(view, ".tc-flash-error")

    rendered = render(view)
    refute rendered =~ "private-imap-host.example"
    refute rendered =~ "transport_failure"
    assert EmailRepo.get(SendClaim, @client_request_id)
  end

  test "exact Sent evidence resolves the claim and removes its row", %{conn: conn} do
    insert_claim()

    Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
      {:ok, [%{"headers" => %{"message-id" => @message_id}}]}
    end)

    {:ok, view, _html} = live(conn, "/data-sources/email")
    render_click(element(view, unknown_send_action("check_unknown_send")))
    _html = render_async(view, 1_000)

    refute has_element?(view, unknown_send_row())
    assert has_element?(view, "#unknown-email-delivery-empty")
    assert has_element?(view, ".tc-flash-info", "Exact Sent-mailbox evidence found")
    assert EmailRepo.get(SendClaim, @client_request_id) == nil
    assert EmailRepo.get_by!(SentMessage, client_request_id: @client_request_id).status == "sent"
  end

  test "duplicate events cannot amplify an in-flight Sent evidence check", %{conn: conn} do
    insert_claim()
    test_pid = self()

    Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
      send(test_pid, {:sent_check_started, self()})

      receive do
        :release -> {:ok, []}
      end
    end)

    {:ok, view, _html} = live(conn, "/data-sources/email")
    render_click(element(view, unknown_send_action("check_unknown_send")))

    assert_receive {:sent_check_started, checker_task}

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='status']",
             "Checking the configured Sent folder"
           )

    assert has_element?(view, "#{unknown_send_action("check_unknown_send")}[disabled]")
    assert has_element?(view, "#{unknown_send_resolution_action("delivered")}[disabled]")
    assert has_element?(view, "#{unknown_send_resolution_action("not_delivered")}[disabled]")

    render_hook(view, "check_unknown_send", %{"id" => @client_request_id})
    render_hook(view, "check_unknown_send", %{"id" => @client_request_id})
    refute_receive {:sent_check_started, _other_task}

    render_hook(view, "prepare_unknown_send_resolution", %{
      "id" => @client_request_id,
      "resolution" => "delivered"
    })

    assert has_element?(view, ".tc-flash-error", "Wait for the Sent evidence check")
    assert reconciliation_pending() == []

    send(checker_task, :release)
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='status']",
             "Delivery remains unknown"
           )
  end

  test "a deferred decision becomes one clear review state until discarded", %{conn: conn} do
    insert_claim()
    {:ok, view, _html} = live(conn, "/data-sources/email")

    render_click(
      element(
        view,
        unknown_send_resolution_action("delivered")
      )
    )

    [first] = reconciliation_pending()
    first_payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(first.id))
    assert first_payload["resolution"] == "delivered"
    assert has_element?(view, "#automation-approval-dialog", "EMAIL DELIVERY APPROVAL")
    assert has_element?(view, "#approval-review-inline-#{first.id}", "Record as delivered")

    render_click(element(view, "#automation-approval-later"))
    refute has_element?(view, "#automation-approval-dialog")
    refute has_element?(view, "#approval-review-#{first.id}")

    assert has_element?(
             view,
             "#{unknown_send_row()} [role='status']",
             "Delivered outcome awaiting approval"
           )

    assert has_element?(
             view,
             "#{unknown_send_row()} [phx-click='review_unknown_send_resolution']",
             "review decision"
           )

    refute has_element?(view, unknown_send_action("check_unknown_send"))
    refute has_element?(view, unknown_send_resolution_action("delivered"))
    refute has_element?(view, unknown_send_resolution_action("not_delivered"))

    {:ok, approvals, _html} = live(conn, "/approvals")
    assert has_element?(approvals, "#approval-review-#{first.id}", "Record as delivered")
    refute has_element?(approvals, "#approval-echo-#{first.id}")

    render_click(
      element(
        view,
        "#{unknown_send_row()} [phx-click='review_unknown_send_resolution']"
      )
    )

    assert [%{id: repeated_id}] = reconciliation_pending()
    assert repeated_id == first.id
    assert has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, "#approval-review-inline-#{first.id}", "Record as delivered")

    refute has_element?(
             view,
             "#approval-review-inline-#{first.id}",
             "Record as not delivered"
           )

    assert has_element?(view, ".tc-flash-info", "Reviewing the existing email delivery decision")

    render_hook(view, "discard_inline_approval", %{"id" => first.id})

    assert Mcp.Approvals.get(first.id).status == "denied"
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, unknown_send_action("check_unknown_send"))
    assert has_element?(view, unknown_send_resolution_action("not_delivered"))
  end

  test "a signed manual classification executes once with a payload-free notice", %{conn: conn} do
    insert_claim()
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/data-sources/email")

    render_click(
      element(
        view,
        unknown_send_resolution_action("not_delivered")
      )
    )

    [row] = reconciliation_pending()
    assert has_element?(view, "#automation-approval-confirm:not([disabled])")

    render_click(element(view, "#automation-approval-confirm"))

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

    completion =
      challenge
      |> signed_assertion(passkey.raw_id, passkey.private_key, 2)
      |> Map.merge(%{
        "request_id" => request_id,
        "ceremony_nonce" => ceremony_nonce
      })

    render_hook(
      view,
      "inline_approval_complete",
      Map.put(completion, "ceremony_nonce", "stale-ceremony")
    )

    assert Mcp.Approvals.get(row.id).status == "pending"
    assert EmailRepo.get(SendClaim, @client_request_id)

    render_hook(view, "inline_approval_complete", completion)

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert EmailRepo.get(SendClaim, @client_request_id) == nil

    assert EmailRepo.get_by!(SentMessage, client_request_id: @client_request_id).status ==
             "failed"

    assert has_element?(view, ".tc-flash-info", "Email delivery recorded as not delivered.")

    flash = view |> element(".tc-flash-info") |> render()
    refute flash =~ "Quarterly report"
    refute flash =~ "owner@example.com"
    refute flash =~ @message_id

    render_hook(view, "inline_approval_complete", completion)
    assert EmailRepo.aggregate(SentMessage, :count, :id) == 1
  end

  test "Approve later keeps the same row executable from Approvals and refreshes Email", %{
    conn: conn
  } do
    insert_claim()
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, email, _html} = live(conn, "/data-sources/email")

    render_click(element(email, unknown_send_resolution_action("not_delivered")))
    [row] = reconciliation_pending()
    render_click(element(email, "#automation-approval-later"))

    assert has_element?(email, unknown_send_row())
    refute has_element?(email, "#automation-approval-dialog")

    {:ok, approvals, _html} = live(conn, "/approvals")
    assert has_element?(approvals, "#approval-review-#{row.id}", "Record as not delivered")

    render_hook(approvals, "approve_begin", %{"id" => row.id})

    assert_push_event(approvals, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    completion =
      challenge
      |> signed_assertion(passkey.raw_id, passkey.private_key, 2)
      |> Map.merge(%{
        "request_id" => request_id,
        "ceremony_nonce" => ceremony_nonce
      })

    render_hook(approvals, "approve_complete", completion)

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert EmailRepo.get(SendClaim, @client_request_id) == nil
    assert eventually(fn -> not has_element?(email, unknown_send_row()) end)
    assert has_element?(email, "#unknown-email-delivery-empty")

    assert EmailRepo.get_by!(SentMessage, client_request_id: @client_request_id).status ==
             "failed"
  end

  defp insert_claim(opts \\ []) do
    client_request_id = Keyword.get(opts, :client_request_id, @client_request_id)
    message_id = Keyword.get(opts, :message_id, @message_id)
    claimed_at = Keyword.get(opts, :claimed_at, 1_753_800_000)

    effect = %{
      "client_request_id" => client_request_id,
      "connection_id" => "conn-email",
      "from" => "owner@example.com",
      "to" => ["owner@example.com"],
      "cc" => ["copy@trusted.example"],
      "recipients" => ["owner@example.com", "copy@trusted.example"],
      "subject" => "Quarterly report",
      "message_id" => message_id,
      "body" => "sensitive message body"
    }

    claim = SendClaim.from_effect(effect, claimed_at)
    EmailRepo.insert!(%{claim | state: "outcome_unknown"})
  end

  defp unknown_send_row do
    "#unknown-email-delivery-list [data-client-request-id='#{@client_request_id}']"
  end

  defp unknown_send_action(event) do
    "#{unknown_send_row()} [phx-click='#{event}']"
  end

  defp unknown_send_resolution_action(resolution) do
    "#{unknown_send_row()} [phx-click='prepare_unknown_send_resolution'][phx-value-resolution='#{resolution}']"
  end

  defp reconciliation_pending do
    Enum.filter(
      Mcp.Approvals.list_pending(),
      &(&1.tool == "console.reconcile_email_send")
    )
  end

  defp eventually(predicate, attempts \\ 50)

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

  defp restore_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:mcp, key)
end
