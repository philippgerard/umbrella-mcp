defmodule McpWeb.Console.SessionControllerTest do
  @moduledoc "Console login: password page rendering + passkey sign-in wiring."
  use ExUnit.Case, async: false
  import Phoenix.ConnTest

  @endpoint McpWeb.ConsoleEndpoint

  alias Mcp.Auth.WebauthnCredential
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Security.StepUpChallenges

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    {:ok, conn: build_conn()}
  end

  test "GET /login renders the password form behind a script-nonce CSP", %{conn: conn} do
    conn = get(conn, "/login")
    body = html_response(conn, 200)
    assert body =~ "owner_password:"
    assert body =~ ~s(name="password")

    assert [csp] = Plug.Conn.get_resp_header(conn, "content-security-policy")
    assert csp =~ "script-src 'self' 'nonce-"
    assert csp =~ "frame-ancestors 'none'"
  end

  test "GET /login omits the passkey option when none is enrolled", %{conn: conn} do
    body = conn |> get("/login") |> html_response(200)
    refute body =~ "Sign in with a passkey"
  end

  test "GET /login offers passkey sign-in when a credential is enrolled", %{conn: conn} do
    enroll!()
    conn = get(conn, "/login")
    body = html_response(conn, 200)
    assert body =~ "Sign in with a passkey"
    assert body =~ "/login/passkey"
    assert is_binary(Plug.Conn.get_session(conn, :console_session_id))
    refute Plug.Conn.get_session(conn, :passkey_login_challenge)

    # the inline passkey script carries the per-request CSP nonce, so it runs.
    [csp] = Plug.Conn.get_resp_header(conn, "content-security-policy")
    nonce = csp |> String.split("'nonce-") |> Enum.at(1) |> String.split("'") |> hd()
    assert body =~ ~s(<script nonce="#{nonce}">)
  end

  test "challenge saturation leaves password login available", %{conn: conn} do
    enroll!()
    Mcp.Security.RateLimiter.clear(:owner_password, "127.0.0.1")

    active_login_challenges =
      StepUpChallenges
      |> :sys.get_state()
      |> Map.fetch!(:purpose_counts)
      |> Map.get(:console_login, 0)

    previous_capacity = Application.fetch_env(:mcp, :console_login_challenge_capacity)
    Application.put_env(:mcp, :console_login_challenge_capacity, active_login_challenges + 1)

    filler_session = "capacity-filler-session-0123456789"
    assert {:ok, _issued} = StepUpChallenges.issue(filler_session, :console_login)

    on_exit(fn ->
      StepUpChallenges.invalidate(filler_session, :console_login)

      case previous_capacity do
        {:ok, capacity} ->
          Application.put_env(:mcp, :console_login_challenge_capacity, capacity)

        :error ->
          Application.delete_env(:mcp, :console_login_challenge_capacity)
      end
    end)

    saturated = get(conn, "/login")
    body = html_response(saturated, 200)

    assert body =~ ~s(id="passkey-unavailable")
    assert body =~ "Passkey sign-in is temporarily unavailable"
    assert body =~ ~s(name="password")
    refute body =~ "Sign in with a passkey"

    authenticated =
      saturated
      |> recycle()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login", %{"password" => "devpassword"})

    assert redirected_to(authenticated) == "/"
    assert Plug.Conn.get_session(authenticated, :console_authed)
  end

  test "POST /login/passkey with an invalid assertion fails and does not authenticate", %{
    conn: conn
  } do
    enroll!()

    conn =
      conn
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login/passkey", %{
        "credential_id" => "x",
        "authenticator_data" => "y",
        "signature" => "z",
        "client_data_json" => "w"
      })

    assert html_response(conn, 401) =~ "Passkey sign-in failed"
    refute Plug.Conn.get_session(conn, :console_authed)
  end

  test "successful password login rotates the Console binding and clears stale Inspector authority",
       %{
         conn: conn
       } do
    enroll!()
    Mcp.Security.RateLimiter.clear(:owner_password, "127.0.0.1")
    old_session_id = "stale-password-session-0123456789"

    issued =
      conn
      |> Plug.Test.init_test_session(%{
        console_return_to: "/approvals/request-password",
        console_session_id: old_session_id,
        inspector_access_until: System.system_time(:second) + 900,
        inspector_credential_id: "stale-credential",
        inspector_credential_row_id: 99
      })
      |> get("/login")

    _challenge = login_challenge(issued)

    conn =
      issued
      |> recycle()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login", %{"password" => "devpassword"})

    assert redirected_to(conn) == "/approvals/request-password"
    assert Plug.Conn.get_session(conn, :console_authed)
    refute Plug.Conn.get_session(conn, :console_return_to)
    refute Plug.Conn.get_session(conn, :console_session_id) == old_session_id
    refute Plug.Conn.get_session(conn, :inspector_access_until)
    refute Plug.Conn.get_session(conn, :inspector_credential_id)
    refute Plug.Conn.get_session(conn, :inspector_credential_row_id)
    assert StepUpChallenges.consume(old_session_id, :console_login) == {:error, :not_found}
  end

  test "successful passkey login rotates the Console binding and clears stale Inspector authority",
       %{
         conn: conn
       } do
    %{raw_id: raw_id, private_key: private_key} = enroll_signing_key!()

    issued =
      conn
      |> Plug.Test.init_test_session(%{
        console_return_to: "/approvals/request-passkey",
        console_session_id: "stale-passkey-session-0123456789",
        inspector_access_until: System.system_time(:second) + 900,
        inspector_credential_id: "stale-credential",
        inspector_credential_row_id: 99
      })
      |> get("/login")

    challenge = login_challenge(issued)
    assertion = signed_assertion(challenge, raw_id, private_key, 0)

    authenticated =
      issued
      |> recycle()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login/passkey", assertion)

    assert redirected_to(authenticated) == "/approvals/request-passkey"
    assert Plug.Conn.get_session(authenticated, :console_authed)
    refute Plug.Conn.get_session(authenticated, :console_return_to)

    refute Plug.Conn.get_session(authenticated, :console_session_id) ==
             "stale-passkey-session-0123456789"

    refute Plug.Conn.get_session(authenticated, :inspector_access_until)
    refute Plug.Conn.get_session(authenticated, :inspector_credential_id)
    refute Plug.Conn.get_session(authenticated, :inspector_credential_row_id)
  end

  test "a zero-counter passkey assertion cannot be replayed with its old pre-auth session", %{
    conn: conn
  } do
    %{raw_id: raw_id, private_key: private_key} = enroll_signing_key!()

    issued = get(conn, "/login")
    assertion = signed_assertion(login_challenge(issued), raw_id, private_key, 0)

    authenticated =
      issued
      |> recycle()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login/passkey", assertion)

    assert redirected_to(authenticated) == "/"
    assert Plug.Conn.get_session(authenticated, :console_authed)

    replayed =
      issued
      |> recycle()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login/passkey", assertion)

    assert html_response(replayed, 401) =~ "Passkey sign-in failed"
    refute Plug.Conn.get_session(replayed, :console_authed)
  end

  test "a missing server-side challenge fails before touching the passkey credential", %{
    conn: conn
  } do
    %{raw_id: raw_id, private_key: private_key} = enroll_signing_key!()

    issued = get(conn, "/login")
    challenge = login_challenge(issued)
    assertion = signed_assertion(challenge, raw_id, private_key, 1)
    session_id = Plug.Conn.get_session(issued, :console_session_id)

    assert {:ok, %{challenge: issued_bytes}} =
             StepUpChallenges.consume(session_id, :console_login)

    assert issued_bytes == challenge.bytes

    rejected =
      issued
      |> recycle()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/login/passkey", assertion)

    assert html_response(rejected, 401) =~ "Passkey sign-in failed"
    refute Plug.Conn.get_session(rejected, :console_authed)

    credential = Repo.get_by!(WebauthnCredential, credential_id: assertion["credential_id"])
    assert credential.sign_count == 0
    assert is_nil(credential.last_used_at)
  end

  defp enroll! do
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => "x", -3 => "y"}

    Repo.insert!(%WebauthnCredential{
      credential_id: "logintest-cred",
      public_key: :erlang.term_to_binary(cose),
      sign_count: 0,
      created_at: System.system_time(:second)
    })
  end

  defp enroll_signing_key! do
    {public_key, private_key} = :crypto.generate_key(:ecdh, :prime256v1)
    <<0x04, x::binary-size(32), y::binary-size(32)>> = public_key
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}
    raw_id = :crypto.strong_rand_bytes(16)

    Repo.insert!(%WebauthnCredential{
      credential_id: Base.url_encode64(raw_id, padding: false),
      public_key: :erlang.term_to_binary(cose),
      sign_count: 0,
      created_at: System.system_time(:second)
    })

    %{raw_id: raw_id, private_key: private_key}
  end

  defp login_challenge(conn) do
    body = html_response(conn, 200)
    [_, options_json] = Regex.run(~r/var opts = (\{.*?\});/s, body)
    %{"challenge" => encoded} = Jason.decode!(options_json)

    encoded
    |> Base.url_decode64!(padding: false)
    |> Mcp.Webauthn.authentication_challenge()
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
