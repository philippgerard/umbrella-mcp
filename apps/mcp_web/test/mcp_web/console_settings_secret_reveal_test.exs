defmodule McpWeb.ConsoleSettingsSecretRevealTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import McpWeb.WebauthnSupport

  alias Mcp.Approvals
  alias Mcp.Approvals.ConsoleAuditEntry
  alias Mcp.Security.SecretRevealGrants

  @endpoint McpWeb.ConsoleEndpoint
  @token String.duplicate("t", 32)

  setup do
    owners =
      for repo <- [
            Mcp.Repos.Auth,
            Mcp.Repos.Approvals,
            Mcp.Repos.Secrets,
            Mcp.Repos.Environment
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_beeper = Application.fetch_env(:mcp, :beeper_ingest_token)
    previous_kagi = Application.fetch_env(:mcp, :kagi_api_key)
    session_id = "settings-reveal-session-0123456789"

    on_exit(fn ->
      SecretRevealGrants.revoke_console_session(session_id)
      SecretRevealGrants.revoke_console_session("other-settings-session-0123456789")

      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
      restore_app_env(:beeper_ingest_token, previous_beeper)
      restore_app_env(:kagi_api_key, previous_kagi)
    end)

    conn = authenticated_conn(session_id)
    {:ok, conn: conn, session_id: session_id}
  end

  test "only a stored Beeper token gets the copy control and plaintext is never rendered", %{
    conn: conn
  } do
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", @token, "test")
    assert :ok = Mcp.Secrets.put("kagi", "api_key", "private-kagi-key", "test")
    enroll_signing_key!()

    {:ok, view, html} = live(conn, "/settings")

    assert has_element?(view, "#secret-reveal-beeper-ingest_token")

    delivery =
      render(view)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#secret-reveal-beeper-ingest_token")

    assert [hook] = LazyHTML.attribute(delivery, "phx-hook")
    assert String.ends_with?(hook, ".SecretCopyDelivery")
    assert LazyHTML.attribute(delivery, "phx-update") == ["ignore"]

    assert has_element?(
             view,
             "#actions-beeper-ingest_token.tc-setting-actions > #secret-reveal-beeper-ingest_token.tc-setting-secret-copy"
           )

    assert has_element?(
             view,
             "#reveal-beeper-ingest_token.tc-btn-link[aria-describedby='secret-reveal-beeper-ingest_token-status']",
             "copy stored token · passkey"
           )

    assert has_element?(
             view,
             "#secret-reveal-beeper-ingest_token-status[role='status'][aria-live='polite']",
             "fresh passkey · one copy"
           )

    assert has_element?(view, "#copy-now-beeper-ingest_token[data-copy-now][hidden]")
    assert has_element?(view, "#dismiss-copy-beeper-ingest_token[data-discard-copy][hidden]")
    assert has_element?(view, "#actions-beeper-ingest_token > #clear-beeper-ingest_token")
    refute has_element?(view, "#secret-reveal-beeper-ingest_token #clear-beeper-ingest_token")

    refute has_element?(view, "#secret-reveal-kagi-api_key")
    refute has_element?(view, "#reveal-kagi-api_key")
    refute html =~ @token
    refute render(view) =~ @token

    assert has_element?(
             view,
             "#set-beeper-ingest_token input[type='password']:not([value])"
           )
  end

  test "environment-only recovery requires explicit import and unset remains unavailable", %{
    conn: conn
  } do
    Application.put_env(:mcp, :beeper_ingest_token, @token)
    {:ok, view, _html} = live(conn, "/settings")

    refute has_element?(view, "#reveal-beeper-ingest_token")
    assert has_element?(view, "#secret-reveal-beeper-ingest_token-env-help", "import beeper/")

    Application.delete_env(:mcp, :beeper_ingest_token)
    send(view.pid, {:resolved, %{id: "none", status: "denied"}})
    _ = :sys.get_state(view.pid)

    assert has_element?(
             view,
             "#secret-reveal-beeper-ingest_token-unset-help",
             "set or import"
           )
  end

  test "zero-passkey and forged nonrecoverable events stage no approval", %{conn: conn} do
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", @token, "test")
    assert :ok = Mcp.Secrets.put("kagi", "api_key", "private-kagi-key", "test")
    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(view, "#reveal-beeper-ingest_token[disabled]")

    html =
      render_click(view, "reveal_secret", %{
        "context" => "beeper",
        "key" => "ingest_token"
      })

    assert html =~ "Enroll a passkey"
    assert Approvals.list_pending() == []

    enroll_signing_key!()

    html =
      render_click(view, "reveal_secret", %{
        "context" => "kagi",
        "key" => "api_key"
      })

    assert html =~ "That credential cannot be copied"
    assert Approvals.list_pending() == []
  end

  test "staging is value-free, revision-bound, and uses the shared exact review", %{
    conn: conn,
    session_id: session_id
  } do
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", @token, "test")
    enroll_signing_key!()
    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#reveal-beeper-ingest_token") |> render_click()

    [pending] = Approvals.list_pending()
    row = Approvals.get(pending.id)
    payload = Approvals.resolved_payload(row)

    assert pending.tool == "console.reveal_secret"
    assert row.expires_at - row.requested_at == SecretRevealGrants.prepared_ttl_seconds()

    assert payload == %{
             "context" => "beeper",
             "key" => "ingest_token",
             "label" => "Bridge ingest token",
             "expected_revision" => payload["expected_revision"],
             "created_by" => "console:owner"
           }

    assert is_binary(payload["expected_revision"])
    refute Map.has_key?(payload, "value")
    refute Map.has_key?(payload, "session_id")
    refute inspect(payload) =~ session_id
    refute inspect(payload) =~ @token
    refute row.payload_json =~ @token

    assert has_element?(
             view,
             ~s(#automation-approval-dialog[data-return-focus="#reveal-beeper-ingest_token"][data-fallback-focus="#reveal-beeper-ingest_token"])
           )

    assert has_element?(view, "#approval-review-#{row.id}", "Authorize one-time copy")
    assert has_element?(view, "#approval-review-#{row.id}", "beeper.ingest_token")
    assert has_element?(view, "#automation-approval-later")

    assert has_element?(
             view,
             "#automation-approval-dialog a[target='_blank'][rel='noopener noreferrer']",
             "open approvals inbox"
           )

    refute render(view) =~ @token
  end

  test "same-session approval delivers an origin capability and controller redeems once", %{
    conn: conn,
    session_id: session_id
  } do
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", @token, "test")
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#reveal-beeper-ingest_token") |> render_click()
    [pending] = Approvals.list_pending()
    complete_inline_approval(view, Approvals.get(pending.id), passkey, 2)

    assert_push_event(view, "settings-secret-reveal-authorized", delivery)
    assert delivery.request_id == pending.id
    assert delivery.target_id == "secret-reveal-beeper-ingest_token"
    assert delivery.expires_in_ms == 30_000
    assert byte_size(delivery.redemption_capability) == 43

    assert {:ok, capability_bytes} =
             Base.url_decode64(delivery.redemption_capability, padding: false)

    assert byte_size(capability_bytes) == 32
    refute inspect(delivery) =~ @token

    row = Approvals.get(pending.id)
    assert row.status == "executed"
    refute row.payload_json =~ @token
    refute row.outcome_json =~ @token
    refute row.payload_json =~ delivery.redemption_capability
    refute row.outcome_json =~ delivery.redemption_capability
    refute render(view) =~ @token
    refute render(view) =~ delivery.redemption_capability

    missing_capability = redeem_conn(session_id, pending.id)
    assert response(missing_capability, 404) == ""

    wrong_capability = redeem_conn(session_id, pending.id, opaque_capability())
    assert response(wrong_capability, 404) == ""

    wrong =
      redeem_conn(
        "other-settings-session-0123456789",
        pending.id,
        delivery.redemption_capability
      )

    assert response(wrong, 404) == ""

    redeemed = redeem_conn(session_id, pending.id, delivery.redemption_capability)
    assert response(redeemed, 200) == @token

    assert Plug.Conn.get_resp_header(redeemed, "cache-control") == [
             "private, no-store, max-age=0"
           ]

    assert Plug.Conn.get_resp_header(redeemed, "pragma") == ["no-cache"]
    assert Plug.Conn.get_resp_header(redeemed, "x-content-type-options") == ["nosniff"]
    assert [content_type] = Plug.Conn.get_resp_header(redeemed, "content-type")
    assert content_type =~ "text/plain"

    replay = redeem_conn(session_id, pending.id, delivery.redemption_capability)
    assert response(replay, 404) == ""

    audits = Mcp.Repos.Approvals.all(ConsoleAuditEntry)
    assert Enum.any?(audits, &(&1.action == "secret_reveal_redeemed"))
    refute inspect(audits) =~ @token
  end

  test "only the originating tab receives a capability after same-session approval", %{
    conn: conn,
    session_id: session_id
  } do
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", @token, "test")
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/settings")
    {:ok, alternate_view, _html} = live(authenticated_conn(session_id), "/settings")

    view |> element("#reveal-beeper-ingest_token") |> render_click()
    [pending] = Approvals.list_pending()
    row = Approvals.get(pending.id)

    wrong_assertion = signed_row_assertion(row, passkey, 2)

    assert {:error, :reveal_unavailable} =
             Approvals.confirm_with_assertion(pending.id, wrong_assertion, %{
               console_session_id: "other-settings-session-0123456789"
             })

    assert Approvals.get(pending.id).status == "pending"
    refute_receive {:resolved, _summary}

    correct_assertion = signed_row_assertion(row, passkey, 3)

    assert {:ok, %{"delivery" => "ephemeral"}} =
             Approvals.confirm_with_assertion(pending.id, correct_assertion, %{
               console_session_id: session_id
             })

    assert_push_event(view, "settings-secret-reveal-authorized", %{
      request_id: request_id,
      redemption_capability: redemption_capability
    })

    assert request_id == pending.id
    assert byte_size(redemption_capability) == 43
    refute_push_event(alternate_view, "settings-secret-reveal-authorized", %{})
  end

  test "disconnect and revision drift both fail closed", %{conn: conn, session_id: session_id} do
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", @token, "test")
    passkey = enroll_signing_key!(sign_count: 1)
    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#reveal-beeper-ingest_token") |> render_click()
    [first] = Approvals.list_pending()
    first_row = Approvals.get(first.id)
    monitor = Process.monitor(view.pid)
    GenServer.stop(view.pid, :normal)
    assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
    _ = :sys.get_state(SecretRevealGrants)

    assert {:error, :reveal_unavailable} =
             Approvals.confirm_with_assertion(
               first.id,
               signed_row_assertion(first_row, passkey, 2),
               %{console_session_id: session_id}
             )

    assert Approvals.get(first.id).status == "pending"

    {:ok, second_view, _html} = live(conn, "/settings")
    second_view |> element("#reveal-beeper-ingest_token") |> render_click()

    second =
      Approvals.list_pending()
      |> Enum.find(&(&1.id != first.id))

    second_row = Approvals.get(second.id)
    complete_inline_approval(second_view, second_row, passkey, 3)
    assert_push_event(second_view, "settings-secret-reveal-authorized", delivery)

    rotated = String.duplicate("n", 32)
    assert :ok = Mcp.Secrets.put("beeper", "ingest_token", rotated, "test")

    failed = redeem_conn(session_id, second.id, delivery.redemption_capability)
    assert response(failed, 404) == ""
    refute failed.resp_body =~ @token
    refute failed.resp_body =~ rotated
  end

  test "redemption route requires authentication and CSRF and is marked log false", %{
    session_id: session_id
  } do
    unauthenticated = build_conn() |> post("/settings/secret-reveal/redeem", %{})
    assert redirected_to(unauthenticated) == "/login"

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      authenticated_conn(session_id)
      |> enforce_csrf()
      |> post("/settings/secret-reveal/redeem", %{"request_id" => Ecto.UUID.generate()})
    end

    route =
      McpWeb.ConsoleRouter.__routes__()
      |> Enum.find(&(&1.path == "/settings/secret-reveal/redeem" and &1.verb == :post))

    assert route.metadata.log == false
  end

  test "copy hook sends the origin capability and enforces resume-aware deadlines" do
    source =
      "../../lib/mcp_web/live/console/settings_live.ex"
      |> Path.expand(__DIR__)
      |> File.read!()

    assert source =~ "redemption_capability: detail.redemption_capability"
    assert source =~ "if (!this.ensureFresh() || this.copying) return"
    assert source =~ "this.deadlineEpochMs = Date.now() + ttl"
    assert source =~ "this.deadlineMonotonicMs"
    assert source =~ ~s|document.addEventListener("visibilitychange", this.onVisibilityChange)|
    assert source =~ ~s|window.addEventListener("pageshow", this.onResume)|
    assert source =~ ~s|window.addEventListener("focus", this.onResume)|
    assert source =~ "disconnected()"
    assert source =~ ~s|this.clearDelivery?.("connection lost · use a fresh passkey"|
    assert source =~ "this.copyControlFocused()"
    assert source =~ "window.requestAnimationFrame"
    assert source =~ ~s|this.copyButton.setAttribute("aria-disabled", "true")|
    assert source =~ ~s|this.copyButton.removeAttribute("aria-disabled")|
    refute source =~ "this.copyButton.disabled = true"
    assert source =~ "this.discardButton.disabled = true"
    assert source =~ "this.discardButton.hidden = true"
    assert source =~ ~s|this.status.textContent = "copying to clipboard…"|
    assert source =~ "if (this.copying) return"

    assert source =~
             ~s|document.removeEventListener("visibilitychange", this.onVisibilityChange)|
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

    assertion = signed_assertion(challenge, passkey.raw_id, passkey.private_key, sign_count)

    render_hook(
      view,
      "inline_approval_complete",
      Map.merge(assertion, %{
        "request_id" => request_id,
        "ceremony_nonce" => ceremony_nonce
      })
    )
  end

  defp signed_row_assertion(row, passkey, sign_count) do
    assertion =
      row
      |> Approvals.challenge()
      |> Mcp.Webauthn.authentication_challenge()
      |> signed_assertion(passkey.raw_id, passkey.private_key, sign_count)

    %{
      credential_id: assertion["credential_id"],
      authenticator_data: assertion["authenticator_data"],
      signature: assertion["signature"],
      client_data_json: assertion["client_data_json"]
    }
  end

  defp redeem_conn(session_id, request_id, redemption_capability \\ nil) do
    page = authenticated_conn(session_id) |> get("/settings")
    csrf = html_capture!(html_response(page, 200), ~r/name="csrf-token" content="([^"]+)"/)

    params =
      %{
        "request_id" => request_id,
        "_csrf_token" => csrf
      }
      |> then(fn params ->
        if is_binary(redemption_capability),
          do: Map.put(params, "redemption_capability", redemption_capability),
          else: params
      end)

    page
    |> recycle()
    |> enforce_csrf()
    |> post("/settings/secret-reveal/redeem", params)
  end

  defp opaque_capability do
    Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  defp authenticated_conn(session_id) do
    build_conn()
    |> Plug.Test.init_test_session(%{
      console_authed: true,
      console_session_id: session_id
    })
  end

  defp html_capture!(html, regex) do
    case Regex.run(regex, html, capture: :all_but_first) do
      [value] -> value
      _ -> flunk("expected #{inspect(regex)} to match response HTML")
    end
  end

  defp enforce_csrf(conn) do
    %{conn | private: Map.delete(conn.private, :plug_skip_csrf_protection)}
  end

  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_app_env(key, :error), do: Application.delete_env(:mcp, key)
end
