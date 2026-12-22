defmodule McpWeb.Console.SettingsStepupTest do
  @moduledoc """
  Settings step-up: endpoint/host catalog fields decide WHERE stored credentials
  are sent, while local timezone changes global date semantics. Changing either
  class is staged as a `console.set_secret` pending action instead of applying
  inline — the executor applies exactly the staged, validated value after the
  passkey ceremony. Bootstrap remains possible before the first passkey exists.
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import McpWeb.WebauthnSupport

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    pid2 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    pid3 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)
    pid4 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Environment, shared: true)
    previous_local_tz = Application.fetch_env(:mcp, :local_tz)
    previous_local_tz_env = System.get_env("LOCAL_TZ")
    previous_email_recipients = Application.fetch_env(:mcp, :email_allowed_recipients)
    previous_email_recipients_env = System.get_env("EMAIL_ALLOWED_RECIPIENTS")
    previous_email_sent_mailbox = Application.fetch_env(:mcp, :email_sent_mailbox)
    previous_email_sent_mailbox_env = System.get_env("EMAIL_SENT_MAILBOX")

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid2)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid3)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid4)
      Application.delete_env(:mcp, :caldav_base_url)
      Application.delete_env(:mcp, :caldav_username)
      Application.delete_env(:mcp, :carddav_base_url)

      case previous_local_tz do
        {:ok, value} -> Application.put_env(:mcp, :local_tz, value)
        :error -> Application.delete_env(:mcp, :local_tz)
      end

      case previous_local_tz_env do
        nil -> System.delete_env("LOCAL_TZ")
        value -> System.put_env("LOCAL_TZ", value)
      end

      restore_app_env(:email_allowed_recipients, previous_email_recipients)
      restore_system_env("EMAIL_ALLOWED_RECIPIENTS", previous_email_recipients_env)
      restore_app_env(:email_sent_mailbox, previous_email_sent_mailbox)
      restore_system_env("EMAIL_SENT_MAILBOX", previous_email_sent_mailbox_env)
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  defp enroll_passkey do
    Mcp.Webauthn.with_enrollment_lock(&insert_passkey/0)
  end

  defp insert_passkey do
    {:ok, _} =
      %Mcp.Auth.WebauthnCredential{}
      |> Ecto.Changeset.change(%{
        credential_id: "cred-settings",
        public_key: :erlang.term_to_binary(%{1 => 2}),
        aaguid: "00000000",
        sign_count: 0,
        created_at: System.system_time(:second)
      })
      |> Mcp.Repos.Auth.insert()

    :ok
  end

  defp finish_first_enrollment_while(event, assert_blocked) do
    parent = self()

    enrollment =
      Task.async(fn ->
        Mcp.Webauthn.with_enrollment_lock(fn ->
          send(parent, :enrollment_boundary_held)

          receive do
            :commit_enrollment -> insert_passkey()
          end
        end)
      end)

    assert_receive :enrollment_boundary_held
    event_task = Task.async(event)

    # A vulnerable direct-bootstrap path finishes while enrollment holds the
    # boundary. The fixed path blocks until it can observe the committed passkey.
    assert nil == Task.yield(event_task, 100)
    assert_blocked.()

    send(enrollment.pid, :commit_enrollment)
    assert :ok = Task.await(enrollment)
    Task.await(event_task)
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

  test "credential destinations and local timezone are flagged step_up" do
    assert Mcp.Secrets.step_up?("caldav", "base_url")
    assert Mcp.Secrets.step_up?("carddav", "base_url")
    assert Mcp.Secrets.step_up?("email", "smtp_relay")
    assert Mcp.Secrets.step_up?("email", "imap_host")
    assert Mcp.Secrets.step_up?("email", "allowed_recipients")
    assert Mcp.Secrets.step_up?("email", "sent_mailbox")
    assert Mcp.Secrets.step_up?("environment", "local_tz")
    assert Mcp.Secrets.step_up?("environment", "location_backfill_floor")

    # credentials themselves are NOT staged (their plaintext must never sit in a
    # pending_actions row) — gating the hosts is what blocks redirection
    refute Mcp.Secrets.step_up?("caldav", "username")
    refute Mcp.Secrets.step_up?("caldav", "password")
    refute Mcp.Secrets.step_up?("email", "smtp_password")
    refute Mcp.Secrets.step_up?("kagi", "api_key")
    refute Mcp.Secrets.step_up?("environment", "sync_enabled")
    refute Mcp.Secrets.step_up?("environment", "travel_calendars")
    refute Mcp.Secrets.step_up?("nope", "nope")
  end

  test "changing the Sent evidence mailbox stages exact passkey review", %{conn: conn} do
    Application.put_env(:mcp, :email_sent_mailbox, "Sent")
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-email-sent_mailbox"), %{
      "context" => "email",
      "key" => "sent_mailbox",
      "value" => "Sent Messages"
    })

    assert Mcp.Secrets.get("email", "sent_mailbox") == nil
    assert Application.get_env(:mcp, :email_sent_mailbox) == "Sent"

    [pending] = Mcp.Approvals.list_pending()
    assert pending.tool == "console.set_secret"
    payload = pending.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert payload["context"] == "email"
    assert payload["key"] == "sent_mailbox"
    assert payload["value"] == "Sent Messages"
    assert is_binary(payload["expected_revision"])
    assert has_element?(view, "#approval-review-#{pending.id}", "email.sent_mailbox")
    assert has_element?(view, "#approval-review-#{pending.id}", "Sent Messages")
  end

  test "email recipients use a generic comma-list control while travel calendars keep discovery",
       %{conn: conn} do
    Application.put_env(:mcp, :email_allowed_recipients, [])
    {:ok, view, html} = live(conn, "/settings")

    assert has_element?(
             view,
             "#set-email-allowed_recipients #value-email-allowed_recipients[type='text'][autocomplete='off'][spellcheck='false']"
           )

    assert has_element?(
             view,
             "#set-email-allowed_recipients #email-allowed-recipients-help",
             "Empty = all recipients"
           )

    refute has_element?(view, "#set-email-allowed_recipients #environment-travel-calendar-picker")

    refute has_element?(
             view,
             "#set-email-allowed_recipients [phx-change='change_travel_calendars']"
           )

    assert has_element?(
             view,
             "#set-environment-travel_calendars[phx-change='change_travel_calendars'] #environment-travel-calendar-picker"
           )

    document = LazyHTML.from_document(html)

    assert Enum.count(LazyHTML.query(document, "#environment-travel-calendar-picker")) == 1
    assert Enum.count(LazyHTML.query(document, "#environment-travel-calendar-selection")) == 1
    assert Enum.count(LazyHTML.query(document, "#discover-environment-travel-calendars")) == 1
  end

  test "non-empty and empty email recipient saves stage normalized lists without applying",
       %{conn: conn} do
    Application.put_env(:mcp, :email_allowed_recipients, ["owner@example.com"])
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-email-allowed_recipients"), %{
      "context" => "email",
      "key" => "allowed_recipients",
      "value" => " Person@Example.com, @EXAMPLE.COM, person@example.com "
    })

    [first] = Mcp.Approvals.list_pending()
    first_payload = first.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert first_payload["value"] == ["person@example.com", "@example.com"]
    assert Mcp.Secrets.get("email", "allowed_recipients") == nil
    assert Application.get_env(:mcp, :email_allowed_recipients) == ["owner@example.com"]

    view |> element("#automation-approval-cancel") |> render_click()

    render_submit(element(view, "#set-email-allowed_recipients"), %{
      "context" => "email",
      "key" => "allowed_recipients",
      "value" => ""
    })

    [second] = Mcp.Approvals.list_pending()
    second_payload = second.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert second.id != first.id
    assert second_payload["value"] == []
    assert has_element?(view, "#approval-review-#{second.id}", "Any recipient (unrestricted)")
    assert Mcp.Secrets.get("email", "allowed_recipients") == nil
    assert Application.get_env(:mcp, :email_allowed_recipients) == ["owner@example.com"]
  end

  test "signed inline approval applies an email recipient list live", %{conn: conn} do
    Application.put_env(:mcp, :email_allowed_recipients, [])
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-email-allowed_recipients"), %{
      "context" => "email",
      "key" => "allowed_recipients",
      "value" => " Owner@Example.com, @EXAMPLE.COM "
    })

    [pending] = Mcp.Approvals.list_pending()
    assert Mcp.Secrets.get("email", "allowed_recipients") == nil
    assert Application.get_env(:mcp, :email_allowed_recipients) == []

    complete_inline_approval(view, Mcp.Approvals.get(pending.id), passkey, 2)

    assert Mcp.Approvals.get(pending.id).status == "executed"

    assert Mcp.Secrets.get("email", "allowed_recipients") ==
             ["owner@example.com", "@example.com"]

    assert Application.get_env(:mcp, :email_allowed_recipients) ==
             ["owner@example.com", "@example.com"]
  end

  test "email recipient clear and env import remain staged and revision-bound", %{conn: conn} do
    System.delete_env("EMAIL_ALLOWED_RECIPIENTS")
    Application.put_env(:mcp, :email_allowed_recipients, [])

    assert :ok =
             Mcp.Secrets.put(
               "email",
               "allowed_recipients",
               ["owner@example.com"],
               "test"
             )

    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#clear-email-allowed_recipients") |> render_click()

    [clear] = Mcp.Approvals.list_pending()
    clear_payload = clear.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert clear.tool == "console.clear_secret"
    assert clear_payload["fallback"] == []
    assert is_binary(clear_payload["expected_revision"])
    assert Mcp.Secrets.get("email", "allowed_recipients") == ["owner@example.com"]

    view |> element("#automation-approval-cancel") |> render_click()
    assert Mcp.Secrets.get("email", "allowed_recipients") == ["owner@example.com"]

    assert :ok = Mcp.Secrets.delete("email", "allowed_recipients", "test")
    System.put_env("EMAIL_ALLOWED_RECIPIENTS", " Imported@Example.com, @EXAMPLE.NET ")

    Application.put_env(
      :mcp,
      :email_allowed_recipients,
      ["imported@example.com", "@example.net"]
    )

    view |> element("#import-email-env") |> render_click()

    import =
      Mcp.Approvals.list_pending()
      |> Enum.find(fn pending ->
        payload = pending.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
        payload["key"] == "allowed_recipients"
      end)

    import_payload = import.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert import.tool == "console.set_secret"
    assert import_payload["value"] == ["imported@example.com", "@example.net"]
    assert is_binary(import_payload["expected_revision"])
    assert Mcp.Secrets.get("email", "allowed_recipients") == nil
  end

  test "a step-up host change opens an exact inline review without applying", %{conn: conn} do
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-caldav-base_url"), %{
      "context" => "caldav",
      "key" => "base_url",
      "value" => "https://dav.attacker.example"
    })

    # nothing applied yet: no stored row, live config unchanged
    assert Mcp.Secrets.get("caldav", "base_url") == nil
    refute Application.get_env(:mcp, :caldav_base_url) == "https://dav.attacker.example"

    # exactly one content-bound pending action was staged
    [p] = Mcp.Approvals.list_pending()
    assert p.tool == "console.set_secret"
    assert p.origin_connection_id == "console"

    # The modal is bound to the exact normalized, persisted bytes.
    row = Mcp.Approvals.get(p.id)
    payload = Mcp.Approvals.resolved_payload(row)
    assert payload["context"] == "caldav" and payload["key"] == "base_url"

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#save-caldav-base_url"][data-fallback-focus="#save-caldav-base_url"])
           )

    assert has_element?(view, "#approval-review-#{p.id}", "caldav.base_url")
    assert has_element?(view, "#approval-review-#{p.id}", "https://dav.attacker.example")

    view |> element("#automation-approval-cancel") |> render_click()

    assert Mcp.Approvals.get(p.id).status == "denied"
    assert Mcp.Secrets.get("caldav", "base_url") == nil
    refute Application.get_env(:mcp, :caldav_base_url) == "https://dav.attacker.example"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "the backfill floor stages instead of starting a historical walk", %{conn: conn} do
    enroll_passkey()
    Application.put_env(:mcp, :environment_location_backfill_floor, nil)
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-environment-location_backfill_floor"), %{
      "context" => "environment",
      "key" => "location_backfill_floor",
      "value" => "2015-01-01"
    })

    # Nothing applied: the worker's range is unchanged, so no historical CalDAV
    # read and no rewrite of derived location rows has been authorized.
    assert Mcp.Secrets.get("environment", "location_backfill_floor") == nil
    assert Application.get_env(:mcp, :environment_location_backfill_floor) == nil

    [p] = Mcp.Approvals.list_pending()
    assert p.tool == "console.set_secret"

    payload = p.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
    assert payload["context"] == "environment"
    assert payload["key"] == "location_backfill_floor"

    # The review names the exact date being authorized, canonicalized.
    assert has_element?(view, "#approval-review-#{p.id}", "environment.location_backfill_floor")
    assert has_element?(view, "#approval-review-#{p.id}", "2015-01-01")

    # An approval opened later from the global inbox has no Settings help text
    # beside it, so the note has to say what approving actually starts. The
    # fallthrough talks about sending credentials to an endpoint.
    assert has_element?(view, "#approval-review-#{p.id}", "historical location backfill walks")
    refute has_element?(view, "#approval-review-#{p.id}", "stored credentials may then be sent")

    view |> element("#automation-approval-cancel") |> render_click()

    assert Mcp.Approvals.get(p.id).status == "denied"
    assert Application.get_env(:mcp, :environment_location_backfill_floor) == nil
  end

  test "a non-step-up field still applies immediately with a passkey enrolled", %{conn: conn} do
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    html =
      render_submit(element(view, "#set-caldav-username"), %{
        "context" => "caldav",
        "key" => "username",
        "value" => "alice"
      })

    assert html =~ "saved (encrypted) and applied"
    assert Mcp.Secrets.get("caldav", "username") == "alice"
    assert Application.get_env(:mcp, :caldav_username) == "alice"
    assert Mcp.Approvals.list_pending() == []
  end

  test "bootstrap: with no passkey enrolled a step-up field applies directly", %{conn: conn} do
    refute Mcp.Webauthn.enrolled?()
    {:ok, view, _html} = live(conn, "/settings")

    html =
      render_submit(element(view, "#set-carddav-base_url"), %{
        "context" => "carddav",
        "key" => "base_url",
        "value" => "https://dav.example.net/contacts/"
      })

    assert html =~ "saved (encrypted) and applied"
    assert Mcp.Secrets.get("carddav", "base_url") == "https://dav.example.net/contacts/"
    assert Mcp.Approvals.list_pending() == []
  end

  test "first-passkey enrollment closes the direct-save bootstrap race", %{conn: conn} do
    refute Mcp.Webauthn.enrolled?()
    {:ok, view, _html} = live(conn, "/settings")

    finish_first_enrollment_while(
      fn ->
        render_submit(element(view, "#set-carddav-base_url"), %{
          "context" => "carddav",
          "key" => "base_url",
          "value" => "https://dav.example.net/contacts/"
        })
      end,
      fn ->
        assert Mcp.Secrets.get("carddav", "base_url") == nil
        assert Mcp.Approvals.list_pending() == []
      end
    )

    assert Mcp.Secrets.get("carddav", "base_url") == nil
    assert [%{tool: "console.set_secret"}] = Mcp.Approvals.list_pending()
    assert has_element?(view, "#automation-approval-dialog")
  end

  test "an empty value on a step-up field is rejected, not staged", %{conn: conn} do
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    html =
      render_submit(element(view, "#set-caldav-base_url"), %{
        "context" => "caldav",
        "key" => "base_url",
        "value" => "   "
      })

    assert html =~ "Enter a value first."
    assert Mcp.Approvals.list_pending() == []
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "a valid timezone change is reviewed and applied through a signed inline approval", %{
    conn: conn
  } do
    Application.put_env(:mcp, :local_tz, "Etc/UTC")
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-environment-local_tz"), %{
      "context" => "environment",
      "key" => "local_tz",
      "value" => "  Europe/Berlin  "
    })

    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"
    assert Mcp.Secrets.get("environment", "local_tz") == nil
    assert has_element?(view, "#set-environment-local_tz input[value='Etc/UTC']")

    [pending] = Mcp.Approvals.list_pending()
    payload = pending.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert pending.tool == "console.set_secret"
    assert payload["value"] == "Europe/Berlin"

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#save-environment-local_tz"][data-fallback-focus="#save-environment-local_tz"])
           )

    assert has_element?(
             view,
             "#approval-review-#{pending.id}",
             "environment.local_tz"
           )

    assert has_element?(view, "#approval-review-#{pending.id}", "Europe/Berlin")

    complete_inline_approval(view, Mcp.Approvals.get(pending.id), passkey, 2)

    assert Mcp.Approvals.get(pending.id).status == "executed"
    assert Mcp.Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, "#set-environment-local_tz input[value='Europe/Berlin']")
  end

  test "approve later preserves one exact timezone request and reopens it on repeat", %{
    conn: conn
  } do
    Application.put_env(:mcp, :local_tz, "Etc/UTC")
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    params = %{
      "context" => "environment",
      "key" => "local_tz",
      "value" => "Europe/Berlin"
    }

    render_submit(element(view, "#set-environment-local_tz"), params)
    [first] = Mcp.Approvals.list_pending()

    view |> element("#automation-approval-later") |> render_click()

    refute has_element?(view, "#automation-approval-dialog")
    assert Mcp.Approvals.get(first.id).status == "pending"
    assert Mcp.Secrets.get("environment", "local_tz") == nil
    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"

    render_submit(element(view, "#set-environment-local_tz"), params)

    assert [%{id: repeated_id}] = Mcp.Approvals.list_pending()
    assert repeated_id == first.id
    assert has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, "#approval-review-#{first.id}", "Europe/Berlin")

    view |> element("#automation-approval-cancel") |> render_click()

    assert Mcp.Approvals.get(first.id).status == "denied"
    assert Mcp.Secrets.get("environment", "local_tz") == nil
    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "an invalid timezone never reaches the approval queue", %{conn: conn} do
    Application.put_env(:mcp, :local_tz, "Etc/UTC")
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    html =
      render_submit(element(view, "#set-environment-local_tz"), %{
        "context" => "environment",
        "key" => "local_tz",
        "value" => "Mars/Olympus_Mons"
      })

    assert html =~ "Enter a valid IANA timezone"
    assert Mcp.Approvals.list_pending() == []
    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "timezone bootstrap applies directly before any passkey exists", %{conn: conn} do
    Application.put_env(:mcp, :local_tz, "Etc/UTC")
    refute Mcp.Webauthn.enrolled?()
    {:ok, view, _html} = live(conn, "/settings")

    html =
      render_submit(element(view, "#set-environment-local_tz"), %{
        "context" => "environment",
        "key" => "local_tz",
        "value" => "America/New_York"
      })

    assert html =~ "saved (encrypted) and applied"
    assert Mcp.Approvals.list_pending() == []
    assert Application.get_env(:mcp, :local_tz) == "America/New_York"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "clearing a stored timezone requires a signed inline approval", %{conn: conn} do
    System.delete_env("LOCAL_TZ")
    assert :ok = Mcp.Secrets.put("environment", "local_tz", "Europe/Berlin", "test")
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#clear-environment-local_tz") |> render_click()

    assert Mcp.Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"
    assert has_element?(view, "#set-environment-local_tz input[value='Europe/Berlin']")

    [pending] = Mcp.Approvals.list_pending()
    payload = pending.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert pending.tool == "console.clear_secret"
    refute Map.has_key?(payload, "value")
    assert payload["fallback"] == "Etc/UTC"
    assert is_binary(payload["expected_revision"])

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#clear-environment-local_tz"][data-fallback-focus="#save-environment-local_tz"])
           )

    assert has_element?(view, "#approval-review-#{pending.id}", "environment.local_tz")
    assert has_element?(view, "#approval-review-#{pending.id}", "Etc/UTC")

    complete_inline_approval(view, Mcp.Approvals.get(pending.id), passkey, 2)

    assert Mcp.Approvals.get(pending.id).status == "executed"
    assert Mcp.Secrets.get("environment", "local_tz") == nil
    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"
    refute has_element?(view, "#automation-approval-dialog")
    refute has_element?(view, "#clear-environment-local_tz")
    assert has_element?(view, "#set-environment-local_tz input[value='Etc/UTC']")
  end

  test "first-passkey enrollment closes the direct-clear bootstrap race", %{conn: conn} do
    assert :ok = Mcp.Secrets.put("environment", "local_tz", "Europe/Berlin", "test")
    refute Mcp.Webauthn.enrolled?()
    {:ok, view, _html} = live(conn, "/settings")

    finish_first_enrollment_while(
      fn -> view |> element("#clear-environment-local_tz") |> render_click() end,
      fn ->
        assert Mcp.Secrets.get("environment", "local_tz") == "Europe/Berlin"
        assert Mcp.Approvals.list_pending() == []
      end
    )

    assert Mcp.Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert [%{tool: "console.clear_secret"}] = Mcp.Approvals.list_pending()
    assert has_element?(view, "#automation-approval-dialog")
  end

  test "environment import stages timezone instead of bypassing passkey approval", %{conn: conn} do
    System.put_env("LOCAL_TZ", "Europe/Berlin")
    Application.put_env(:mcp, :local_tz, "Europe/Berlin")
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    html = view |> element("#import-environment-env") |> render_click()

    assert html =~ "security-sensitive import"
    assert Mcp.Secrets.get("environment", "local_tz") == nil

    [pending] = Mcp.Approvals.list_pending()
    payload = pending.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert pending.tool == "console.set_secret"
    assert payload["context"] == "environment"
    assert payload["key"] == "local_tz"
    assert payload["value"] == "Europe/Berlin"
    assert is_binary(payload["expected_revision"])

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#import-environment-env"][data-fallback-focus="#import-environment-env"])
           )

    assert has_element?(view, "#approval-review-#{pending.id}", "Europe/Berlin")
  end

  test "multiple sensitive env imports are presented sequentially in the same flow", %{conn: conn} do
    previous_smtp_env = System.get_env("EMAIL_SMTP_RELAY")
    previous_imap_env = System.get_env("EMAIL_IMAP_HOST")
    previous_smtp = Application.fetch_env(:mcp, :email_smtp_relay)
    previous_imap = Application.fetch_env(:mcp, :email_imap_host)

    on_exit(fn ->
      restore_system_env("EMAIL_SMTP_RELAY", previous_smtp_env)
      restore_system_env("EMAIL_IMAP_HOST", previous_imap_env)
      restore_app_env(:email_smtp_relay, previous_smtp)
      restore_app_env(:email_imap_host, previous_imap)
    end)

    System.put_env("EMAIL_SMTP_RELAY", "smtp.example.test")
    System.put_env("EMAIL_IMAP_HOST", "imap.example.test")
    Application.put_env(:mcp, :email_smtp_relay, "smtp.example.test")
    Application.put_env(:mcp, :email_imap_host, "imap.example.test")
    Application.put_env(:mcp, :email_allowed_recipients, [])

    enroll_passkey()
    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#import-email-env") |> render_click()

    pending = Mcp.Approvals.list_pending()
    assert length(pending) == 2

    smtp =
      Enum.find(pending, fn row ->
        Mcp.Approvals.resolved_payload(Mcp.Approvals.get(row.id))["key"] == "smtp_relay"
      end)

    imap =
      Enum.find(pending, fn row ->
        Mcp.Approvals.resolved_payload(Mcp.Approvals.get(row.id))["key"] == "imap_host"
      end)

    assert has_element?(view, "#approval-review-#{smtp.id}", "smtp.example.test")
    refute has_element?(view, "#approval-review-#{imap.id}")

    view |> element("#automation-approval-later") |> render_click()

    assert Mcp.Approvals.get(smtp.id).status == "pending"
    assert has_element?(view, "#approval-review-#{imap.id}", "imap.example.test")

    view |> element("#automation-approval-cancel") |> render_click()

    assert Mcp.Approvals.get(imap.id).status == "denied"
    assert Mcp.Approvals.get(smtp.id).status == "pending"
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "first-passkey enrollment closes the direct-import bootstrap race", %{conn: conn} do
    System.put_env("LOCAL_TZ", "Europe/Berlin")
    Application.put_env(:mcp, :local_tz, "Europe/Berlin")
    refute Mcp.Webauthn.enrolled?()
    {:ok, view, _html} = live(conn, "/settings")

    html =
      finish_first_enrollment_while(
        fn -> view |> element("#import-environment-env") |> render_click() end,
        fn ->
          assert Mcp.Secrets.get("environment", "local_tz") == nil
          assert Mcp.Approvals.list_pending() == []
        end
      )

    assert html =~ "security-sensitive import"
    assert Mcp.Secrets.get("environment", "local_tz") == nil
    assert [%{tool: "console.set_secret"}] = Mcp.Approvals.list_pending()
    assert has_element?(view, "#automation-approval-dialog")
  end

  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)

  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_app_env(key, :error), do: Application.delete_env(:mcp, key)
end
