defmodule McpWeb.ConsoleInspectorAccessTest do
  use McpWeb.ConnCase, async: false

  @endpoint McpWeb.ConsoleEndpoint

  import Ecto.Query

  alias Mcp.Approvals.ConsoleAuditEntry
  alias Mcp.Auth.WebauthnCredential
  alias Mcp.Security.{InspectorGrants, StepUpChallenges}
  alias McpWeb.Console.{InspectorAccess, InspectorOnMount, InspectorUnlockController}

  setup do
    if is_nil(Process.whereis(StepUpChallenges)) do
      start_supervised!(StepUpChallenges)
    end

    :ok
  end

  describe "router-level access boundary" do
    test "unauthenticated Inspector pages and assets stop at Console login", %{conn: conn} do
      assert conn |> get("/inspector") |> redirected_to() == "/login"

      assert build_conn()
             |> get("/inspector/assets/document/1/content")
             |> redirected_to() == "/login"
    end

    test "a Console session alone is redirected to unlock on pages and asset HTTP", %{conn: conn} do
      console_conn = init_test_session(conn, %{console_authed: true})

      assert console_conn |> get("/inspector") |> redirected_to() ==
               InspectorAccess.unlock_path("/inspector")

      assert build_conn()
             |> init_test_session(%{console_authed: true})
             |> get("/inspector/assets/food/7/content?verify=1")
             |> redirected_to() ==
               InspectorAccess.unlock_path("/inspector/assets/food/7/content?verify=1")
    end

    test "unlock route is Console-authenticated, CSRF-protected, and CSP-nonce wired", %{
      conn: conn
    } do
      enroll_passkey(sign_count: 0)

      assert conn |> get("/inspector/unlock") |> redirected_to() == "/login"

      console_conn = init_test_session(conn, %{console_authed: true})
      unlock_conn = get(console_conn, "/inspector/unlock")
      body = html_response(unlock_conn, 200)

      assert [csp] = get_resp_header(unlock_conn, "content-security-policy")
      nonce = csp |> String.split("'nonce-") |> Enum.at(1) |> String.split("'") |> hd()
      assert body =~ ~s(<script nonce="#{nonce}">)
      assert get_resp_header(unlock_conn, "cache-control") == ["private, no-store"]

      assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
        unlock_conn
        |> recycle()
        |> enforce_csrf()
        |> post("/inspector/unlock", %{})
      end
    end

    test "a valid routed ceremony opens the live route with the renewed cookie", %{conn: conn} do
      %{raw_id: raw_id, private_key: private_key} = enroll_passkey(sign_count: 0)

      unlock_conn =
        conn
        |> init_test_session(%{console_authed: true})
        |> get("/inspector/unlock?return_to=%2Finspector")

      body = html_response(unlock_conn, 200)
      challenge_b64 = html_capture!(body, ~r/"challenge":"([^"]+)"/)
      csrf = html_capture!(body, ~r/name="_csrf_token" value="([^"]+)"/)

      challenge =
        challenge_b64
        |> Base.url_decode64!(padding: false)
        |> Mcp.Webauthn.authentication_challenge()

      params =
        challenge
        |> signed_assertion(raw_id, private_key, 0)
        |> Map.put("_csrf_token", csrf)

      granted =
        unlock_conn
        |> recycle()
        |> enforce_csrf()
        |> post("/inspector/unlock", params)

      assert redirected_to(granted) == "/inspector"

      inspector = granted |> recycle() |> get("/inspector")
      body = html_response(inspector, 200)
      assert body =~ ~s(id="inspector-expiry")
      assert get_resp_header(inspector, "cache-control") == ["private, no-store"]
    end
  end

  describe "unlock controller" do
    test "fails closed with no enrolled passkey and never offers a password fallback", %{
      conn: conn
    } do
      conn =
        conn
        |> authenticated_session("no-passkey-session-0123456789")
        |> assign(:csp_nonce, "test-nonce")
        |> InspectorUnlockController.new(%{"return_to" => "/inspector/health"})

      body = html_response(conn, 403)
      assert body =~ ~s(id="inspector-unavailable-title")
      assert body =~ ~s(id="inspector-security-link")
      refute body =~ ~s(name="password")
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    end

    test "GET issues a server-side challenge and sanitizes return_to", %{conn: conn} do
      enroll_passkey(sign_count: 0)
      session_id = "unsafe-return-session-0123456789"

      conn =
        conn
        |> authenticated_session(session_id)
        |> assign(:csp_nonce, "test-nonce")
        |> InspectorUnlockController.new(%{"return_to" => "https://evil.example/steal"})

      body = html_response(conn, 200)
      assert body =~ ~s(id="inspector-passkey-button")
      assert body =~ ~s(userVerification: "required")
      refute body =~ "evil.example"

      assert {:ok, issued} = StepUpChallenges.consume(session_id, :inspector)
      assert issued.return_to == "/inspector"
      assert byte_size(issued.challenge) == 32
    end

    test "a real assertion grants one fixed window, rotates the binding id, and audits once", %{
      conn: conn
    } do
      %{raw_id: raw_id, private_key: private_key, credential_id: credential_id} =
        enroll_passkey(sign_count: 0)

      session_id = "successful-unlock-session-012345"
      return_to = "/inspector/health?collection=vitals"
      {:ok, issued} = StepUpChallenges.issue(session_id, :inspector, return_to)
      challenge = Mcp.Webauthn.authentication_challenge(issued.challenge)
      assertion = signed_assertion(challenge, raw_id, private_key, 0)

      original_conn =
        conn
        |> authenticated_session(session_id)
        |> assign(:csp_nonce, "test-nonce")

      before_unlock = InspectorAccess.now()
      granted = InspectorUnlockController.create(original_conn, assertion)

      assert redirected_to(granted) == return_to
      assert get_session(granted, :inspector_credential_id) == credential_id

      assert get_session(granted, :inspector_credential_row_id) ==
               Mcp.Webauthn.get_by_credential_id(credential_id).id

      assert get_session(granted, :console_session_id) != session_id
      assert granted.private.plug_session_info == :renew

      access_until = get_session(granted, :inspector_access_until)
      assert access_until in (before_unlock + 900)..(InspectorAccess.now() + 900)
      assert InspectorAccess.valid?(get_session(granted))
      assert get_resp_header(granted, "cache-control") == ["private, no-store"]

      assert [audit] =
               Mcp.Repos.Approvals.all(
                 from(a in ConsoleAuditEntry, where: a.action == "inspector_unlock")
               )

      assert audit.actor == Mcp.Auth.Config.owner_username()
      assert is_nil(audit.target)

      # The original signed-cookie state still names the old session id. Its
      # challenge was atomically consumed before verification, so replay fails
      # even though this authenticator intentionally uses a 0/0 sign counter.
      replayed = InspectorUnlockController.create(original_conn, assertion)
      assert html_response(replayed, 401) =~ "No Inspector access was granted"

      assert Mcp.Repos.Approvals.aggregate(
               from(a in ConsoleAuditEntry, where: a.action == "inspector_unlock"),
               :count
             ) == 1
    end

    test "credential removal after challenge issue cannot grant access", %{conn: conn} do
      %{credential: credential, raw_id: raw_id, private_key: private_key} =
        enroll_passkey(sign_count: 0)

      session_id = "removed-credential-session-012345"
      {:ok, issued} = StepUpChallenges.issue(session_id, :inspector, "/inspector")
      challenge = Mcp.Webauthn.authentication_challenge(issued.challenge)
      assertion = signed_assertion(challenge, raw_id, private_key, 0)
      {:ok, _deleted} = Mcp.Webauthn.delete(credential.id)

      result =
        conn
        |> authenticated_session(session_id)
        |> assign(:csp_nonce, "test-nonce")
        |> InspectorUnlockController.create(assertion)

      assert html_response(result, 403) =~ "Inspector unavailable"
      refute get_session(result, :inspector_access_until)

      refute Mcp.Repos.Approvals.exists?(
               from(a in ConsoleAuditEntry, where: a.action == "inspector_unlock")
             )
    end
  end

  describe "RequireInspectorAccess" do
    test "rejects a missing Console session even if Inspector fields are present", %{conn: conn} do
      credential = enroll_passkey(sign_count: 0)
      session = inspector_session(credential, InspectorAccess.now() + 900)

      conn =
        conn
        |> init_test_session(Map.delete(session, :console_authed))
        |> McpWeb.Console.RequireInspectorAccess.call([])

      assert conn.halted
      assert redirected_to(conn) == "/login"
      refute get_session(conn, :inspector_access_until)
    end

    test "a Console session alone is redirected to a fresh Inspector ceremony", %{conn: conn} do
      conn =
        conn
        |> Map.put(:request_path, "/inspector/health")
        |> init_test_session(%{console_authed: true})
        |> McpWeb.Console.RequireInspectorAccess.call([])

      assert conn.halted
      assert redirected_to(conn) == InspectorAccess.unlock_path("/inspector/health")
    end

    test "passes a live fixed window without extending it and emits no-store", %{conn: conn} do
      credential = enroll_passkey(sign_count: 0)
      access_until = InspectorAccess.now() + 30

      conn =
        conn
        |> init_test_session(inspector_session(credential, access_until))
        |> McpWeb.Console.RequireInspectorAccess.call([])

      refute conn.halted
      assert get_session(conn, :inspector_access_until) == access_until
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "rejects the exact deadline and preserves only an Inspector return path", %{conn: conn} do
      credential = enroll_passkey(sign_count: 0)
      now = InspectorAccess.now()

      conn =
        conn
        |> Map.put(:request_path, "/inspector/assets/food/7")
        |> Map.put(:query_string, "verify=1")
        |> init_test_session(inspector_session(credential, now))
        |> McpWeb.Console.RequireInspectorAccess.call([])

      assert conn.halted

      assert redirected_to(conn) ==
               InspectorAccess.unlock_path("/inspector/assets/food/7?verify=1")

      refute get_session(conn, :inspector_access_until)
      refute get_session(conn, :inspector_credential_id)
      refute get_session(conn, :inspector_credential_row_id)
    end

    test "removing the proving credential revokes an otherwise-live window", %{conn: conn} do
      passkey = enroll_passkey(sign_count: 0)
      session = inspector_session(passkey, InspectorAccess.now() + 900)
      {:ok, _} = Mcp.Webauthn.delete(passkey.credential.id)

      conn =
        conn
        |> Map.put(:request_path, "/inspector")
        |> init_test_session(session)
        |> McpWeb.Console.RequireInspectorAccess.call([])

      assert conn.halted
      assert redirected_to(conn) == InspectorAccess.unlock_path("/inspector")
    end

    test "re-enrolling the same credential id does not revive an old window", %{conn: conn} do
      passkey = enroll_passkey(sign_count: 0)
      session = inspector_session(passkey, InspectorAccess.now() + 900)
      old_row_id = passkey.credential.id

      {:ok, deleted} = Mcp.Webauthn.delete(old_row_id)

      replacement =
        Mcp.Repos.Auth.insert!(%WebauthnCredential{
          credential_id: deleted.credential_id,
          public_key: deleted.public_key,
          aaguid: deleted.aaguid,
          sign_count: deleted.sign_count,
          created_at: System.system_time(:second)
        })

      refute replacement.id == old_row_id

      conn =
        conn
        |> Map.put(:request_path, "/inspector")
        |> init_test_session(session)
        |> McpWeb.Console.RequireInspectorAccess.call([])

      assert conn.halted
      assert redirected_to(conn) == InspectorAccess.unlock_path("/inspector")
    end
  end

  describe "Console session binding" do
    test "rotation changes the challenge binding and revokes stale Inspector authority", %{
      conn: conn
    } do
      passkey = enroll_passkey(sign_count: 0)
      old_session_id = "old-console-session-0123456789"
      access_until = InspectorAccess.now() + 900
      old_session = inspector_session(passkey, access_until, old_session_id)
      {:ok, _challenge} = StepUpChallenges.issue(old_session_id, :inspector, "/inspector")

      original_cookie = init_test_session(conn, old_session)

      rotated =
        InspectorAccess.rotate_console_session_id(original_cookie)

      new_id = get_session(rotated, :console_session_id)
      assert is_binary(new_id) and byte_size(new_id) >= 32
      refute new_id == old_session_id
      refute get_session(rotated, :inspector_access_until)
      refute get_session(rotated, :inspector_credential_id)
      refute get_session(rotated, :inspector_credential_row_id)

      assert {:error, :not_found} = StepUpChallenges.consume(old_session_id, :inspector)

      # A copied pre-rotation cookie still has correctly signed fields, but its
      # server-side grant is gone and no longer carries authority.
      replayed = McpWeb.Console.RequireInspectorAccess.call(original_cookie, [])
      assert replayed.halted
      assert redirected_to(replayed) == InspectorAccess.unlock_path("/inspector")
    end

    test "logout revokes the server grant and outstanding challenge for copied cookies", %{
      conn: conn
    } do
      passkey = enroll_passkey(sign_count: 0)
      session_id = "logout-console-session-0123456789"
      session = inspector_session(passkey, InspectorAccess.now() + 900, session_id)
      {:ok, _challenge} = StepUpChallenges.issue(session_id, :inspector, "/inspector")
      copied_cookie = init_test_session(conn, session)

      logged_out = post(copied_cookie, "/logout", %{})
      assert redirected_to(logged_out) == "/login"
      assert {:error, :not_found} = StepUpChallenges.consume(session_id, :inspector)

      replayed = McpWeb.Console.RequireInspectorAccess.call(copied_cookie, [])
      assert replayed.halted
      assert redirected_to(replayed) == InspectorAccess.unlock_path("/inspector")
    end
  end

  describe "InspectorOnMount" do
    test "mount requires the Console session before considering Inspector authority" do
      socket = lifecycle_socket()

      assert {:halt, redirected} = InspectorOnMount.on_mount(:default, %{}, %{}, socket)
      assert {:redirect, %{to: "/login"}} = redirected.redirected
    end

    test "attaches params/event/info guards and each guard rejects an expired deadline" do
      passkey = enroll_passkey(sign_count: 0)
      session = inspector_session(passkey, InspectorAccess.now() + 900)

      assert {:cont, mounted} =
               InspectorOnMount.on_mount(:default, %{}, session, lifecycle_socket())

      lifecycle = mounted.private.lifecycle
      assert length(lifecycle.handle_params) == 1
      assert length(lifecycle.handle_event) == 1
      assert length(lifecycle.handle_info) == 1
      assert length(lifecycle.handle_async) == 1

      assert {:cont, with_path} =
               InspectorOnMount.guard_params(
                 %{},
                 "https://console.test/inspector/food?collection=entries",
                 mounted
               )

      assert with_path.assigns.inspector_return_to == "/inspector/food?collection=entries"

      expired =
        Phoenix.Component.assign(
          with_path,
          :inspector_access_until,
          InspectorAccess.now()
        )

      assert_expired_redirect(InspectorOnMount.guard_event("select", %{}, expired))
      assert_expired_redirect(InspectorOnMount.guard_async(:load, {:ok, :result}, expired))
      assert_expired_redirect(InspectorOnMount.guard_params(%{}, "/inspector/bank", expired))
      assert_expired_redirect(InspectorOnMount.guard_info(:reload, expired))
      assert_expired_redirect(InspectorOnMount.guard_info(:inspector_access_expired, expired))
    end
  end

  defp authenticated_session(conn, session_id) do
    init_test_session(conn, %{console_authed: true, console_session_id: session_id})
  end

  defp inspector_session(passkey, access_until, session_id \\ nil) do
    session_id = session_id || InspectorAccess.new_console_session_id()

    :ok =
      InspectorGrants.grant(
        session_id,
        access_until,
        passkey.credential_id,
        passkey.credential.id
      )

    %{
      console_authed: true,
      console_session_id: session_id,
      inspector_access_until: access_until,
      inspector_credential_id: passkey.credential_id,
      inspector_credential_row_id: passkey.credential.id
    }
  end

  defp lifecycle_socket do
    %Phoenix.LiveView.Socket{
      router: McpWeb.ConsoleRouter,
      private: %{
        live_temp: %{},
        lifecycle: Phoenix.LiveView.Lifecycle.build([])
      }
    }
  end

  defp assert_expired_redirect({:halt, socket}) do
    assert {:redirect, %{to: path}} = socket.redirected
    assert String.starts_with?(path, "/inspector/unlock?")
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

  defp enroll_passkey(opts) do
    sign_count = Keyword.fetch!(opts, :sign_count)
    {public_key, private_key} = :crypto.generate_key(:ecdh, :prime256v1)
    <<0x04, x::binary-size(32), y::binary-size(32)>> = public_key
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}
    raw_id = :crypto.strong_rand_bytes(16)
    credential_id = Base.url_encode64(raw_id, padding: false)

    credential =
      Mcp.Repos.Auth.insert!(%WebauthnCredential{
        credential_id: credential_id,
        public_key: :erlang.term_to_binary(cose),
        aaguid: "00000000",
        sign_count: sign_count,
        created_at: System.system_time(:second)
      })

    %{
      credential: credential,
      credential_id: credential_id,
      raw_id: raw_id,
      private_key: private_key
    }
  end

  defp signed_assertion(challenge, raw_id, private_key, sign_count) do
    client_data =
      Jason.encode!(%{
        type: "webauthn.get",
        challenge: Base.url_encode64(challenge.bytes, padding: false),
        origin: challenge.origin
      })

    authenticator_data =
      :crypto.hash(:sha256, challenge.rp_id) <>
        <<0x05>> <> <<sign_count::unsigned-big-integer-size(32)>>

    signature =
      :crypto.sign(
        :ecdsa,
        :sha256,
        authenticator_data <> :crypto.hash(:sha256, client_data),
        [private_key, :prime256v1]
      )

    %{
      "credential_id" => Base.url_encode64(raw_id, padding: false),
      "authenticator_data" => Base.url_encode64(authenticator_data, padding: false),
      "signature" => Base.url_encode64(signature, padding: false),
      "client_data_json" => Base.url_encode64(client_data, padding: false)
    }
  end
end
