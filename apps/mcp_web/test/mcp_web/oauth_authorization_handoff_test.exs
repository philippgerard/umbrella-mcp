defmodule McpWeb.OAuthAuthorizationHandoffTest do
  @moduledoc """
  OAuth authorization handoff boundary: the public origin validates and stages
  only an opaque id; the private Console origin performs the fresh factor
  ceremony and issues the single-use code.
  """
  use McpWeb.ConnCase, async: false

  alias Mcp.Auth
  alias Mcp.Auth.AuthorizationRequest
  alias Mcp.Auth.AuthorizationRequests
  alias Mcp.Approvals.ConsoleAuditEntry
  alias Mcp.Repos.Approvals, as: ApprovalsRepo
  alias Mcp.Repos.Auth, as: Repo

  import McpWeb.WebauthnSupport

  @console_endpoint McpWeb.ConsoleEndpoint
  @owner_password "devpassword"
  @redirect_uri "https://claude.ai/api/mcp/auth_callback"

  test "public GET stages an opaque request and redirects without leaking OAuth params" do
    client_id = register_client("public-handoff")
    {_verifier, params} = pkce_params(client_id, "time:read mcp:read")

    public = get(build_conn(), "/oauth/authorize", params)
    location = redirected_to(public, 302)
    id = opaque_id(location)

    assert location == "https://console.test/oauth/authorize/#{id}"
    refute location =~ "client_id="
    refute location =~ "redirect_uri="
    refute location =~ "code_challenge="
    refute location =~ "password"
    refute location =~ "code="
    assert get_resp_header(public, "cache-control") == ["no-store"]
    assert get_resp_header(public, "referrer-policy") == ["no-referrer"]

    assert {:ok, row} = AuthorizationRequests.get(id)
    assert row.client_id == client_id
    assert row.redirect_uri == @redirect_uri
    assert row.code_challenge == params["code_challenge"]
    assert row.requested_scope == "time:read mcp:read"
    assert is_nil(row.selected_scope)
  end

  test "public POST stages only the OAuth request and never accepts approval fields" do
    client_id = register_client("public-post-handoff")
    {_verifier, params} = pkce_params(client_id, "time:read")

    public =
      build_conn()
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post(
        "/oauth/authorize",
        Map.merge(params, %{
          "decision" => "allow",
          "password" => @owner_password,
          "grant_scopes" => ["time:read"]
        })
      )

    id = public |> redirected_to(302) |> opaque_id()
    assert {:ok, row} = AuthorizationRequests.get(id)
    assert row.status == "pending"
    assert is_nil(row.selected_scope)
    assert Repo.aggregate(Auth.AuthCode, :count) == 0
  end

  test "zero-passkey password ceremony issues a code and token from the Console origin" do
    client_id = register_client("password-path")
    {verifier, params} = pkce_params(client_id, "time:read mcp:read")
    id = stage!(params)

    page_conn = console_get("/oauth/authorize/#{id}")
    page = html_response(page_conn, 200)
    assert page =~ ~s(id="oauth-owner-password")
    assert page =~ "No passkey is enrolled"
    assert page =~ ~s(action="/oauth/authorize/#{id}/password")
    assert_scope_presets_present(page)
    assert_scope_preset_class(page, "time:read", "read")
    assert_scope_preset_class(page, "logbook:write", "write")
    assert_scope_preset_class(page, "email:send", "write")
    refute page =~ ~s(value="offline_access")
    assert get_resp_header(page_conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(page_conn, "referrer-policy") == ["no-referrer"]

    approved =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read", "mcp:read"]
      })

    location =
      callback_from_continue_page(approved,
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"], @owner_password]
      )

    assert location =~ "state=st"
    code = code_from_redirect(location)

    tokens = exchange_code(client_id, verifier, code)
    assert tokens["token_type"] == "Bearer"
    assert MapSet.new(String.split(tokens["scope"])) == MapSet.new(["time:read", "mcp:read"])

    assert %ConsoleAuditEntry{} =
             password_audit =
             ApprovalsRepo.get_by(ConsoleAuditEntry,
               action: "oauth_connection_authorized_password"
             )

    assert %{
             "client_id" => ^client_id,
             "granted_scope" => granted,
             "redirect_uri" => @redirect_uri,
             "credential_id" => nil
           } = Jason.decode!(password_audit.target)

    assert MapSet.new(String.split(granted)) == MapSet.new(["time:read", "mcp:read"])

    assert {:error, :resolved} = AuthorizationRequests.get(id)
  end

  test "scope preset fields are presentation-only and grant no password authority" do
    client_id = register_client("forged-password-preset")
    {verifier, params} = pkce_params(client_id, "time:read mcp:read")
    id = stage!(params)

    code =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "scope_preset" => "all",
        "grant_all" => "true"
      })
      |> callback_from_continue_page(
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"], @owner_password]
      )
      |> code_from_redirect()

    assert exchange_code(client_id, verifier, code)["scope"] == ""
  end

  test "offline_access is accepted as a refresh capability without becoming tool authority" do
    client_id = register_client("offline-capability")
    {verifier, params} = pkce_params(client_id, "offline_access time:read")
    id = stage!(params)

    page = console_get("/oauth/authorize/#{id}") |> html_response(200)
    assert page =~ "offline_access time:read"
    refute page =~ ~s(value="offline_access")

    code =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read"]
      })
      |> callback_from_continue_page(
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"], @owner_password]
      )
      |> code_from_redirect()

    tokens = exchange_code(client_id, verifier, code)
    assert tokens["scope"] == "time:read"
    assert is_binary(tokens["refresh_token"])

    refreshed =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "refresh_token",
        "refresh_token" => tokens["refresh_token"],
        "client_id" => client_id
      })
      |> json_response(200)

    assert refreshed["scope"] == "time:read"
  end

  test "password ceremony continues to an HTTP loopback redirect with a dynamic port" do
    registered_loopback = "http://127.0.0.1:1111/callback"
    requested_loopback = "http://127.0.0.1:53123/callback"
    client_id = register_client("loopback-dynamic-port", [registered_loopback])

    {verifier, params} =
      pkce_params(client_id, "time:read", %{
        "redirect_uri" => requested_loopback,
        "state" => "loopback-state"
      })

    id = stage!(params)

    approved =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read"]
      })

    location =
      callback_from_continue_page(approved,
        redirect_uri: requested_loopback,
        refute_leaks: [client_id, params["code_challenge"], @owner_password]
      )

    assert String.starts_with?(location, requested_loopback <> "?")
    assert location =~ "state=loopback-state"

    code = code_from_redirect(location)

    tokens = exchange_code(client_id, verifier, code, requested_loopback)
    assert tokens["scope"] == "time:read"
  end

  test "passkey ceremony binds selected safe and sensitive scopes and exchanges the issued code" do
    passkey = enroll_signing_key!()
    client_id = register_client("passkey-path")
    {verifier, params} = pkce_params(client_id, "time:read mcp:read email:send alpaca:trade")
    id = stage!(params)

    page = console_get("/oauth/authorize/#{id}") |> html_response(200)
    assert page =~ "A passkey is enrolled"
    assert page =~ ~s(action="/oauth/authorize/#{id}/prepare")
    refute page =~ ~s(id="oauth-owner-password")
    assert_scope_presets_present(page)
    assert_scope_enabled(page, "email:send")
    assert_scope_enabled(page, "alpaca:trade")
    assert_scope_preset_class(page, "email:send", "write")
    assert_scope_preset_class(page, "alpaca:trade", "write")
    assert page =~ "fresh passkey confirmation"
    assert page =~ "including sensitive scopes"

    prepared =
      console_post("/oauth/authorize/#{id}/prepare", %{
        "grant_scopes" => ["time:read", "mcp:read", "email:send", "alpaca:trade"]
      })

    prepared_html = html_response(prepared, 200)
    assert prepared_html =~ "Confirm exact grant"
    assert prepared_html =~ ~s(id="oauth-selected-scopes")
    assert prepared_html =~ "time:read"
    assert prepared_html =~ "mcp:read"
    selected = selected_scope_block(prepared_html)
    assert selected =~ "email:send"
    assert selected =~ "alpaca:trade"

    row = Repo.get!(AuthorizationRequest, id)
    assert row.status == "prepared"

    assert scopes(row.selected_scope) ==
             scopes(["time:read", "mcp:read", "email:send", "alpaca:trade"])

    assert is_binary(row.challenge)

    challenge = Mcp.Webauthn.authentication_challenge(row.challenge)
    assertion = signed_assertion(challenge, passkey.raw_id, passkey.private_key, 1)

    approved = console_post("/oauth/authorize/#{id}/passkey", assertion)

    code =
      approved
      |> callback_from_continue_page(
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"]]
      )
      |> code_from_redirect()

    tokens = exchange_code(client_id, verifier, code)

    assert scopes(tokens["scope"]) ==
             scopes(["time:read", "mcp:read", "email:send", "alpaca:trade"])

    consumed = Repo.get!(AuthorizationRequest, id)
    assert consumed.status == "consumed"
    assert consumed.authentication_method == "passkey"
    assert consumed.credential_id == passkey.credential_id
    assert is_nil(consumed.challenge)

    assert %ConsoleAuditEntry{} =
             passkey_audit =
             ApprovalsRepo.get_by(ConsoleAuditEntry,
               action: "oauth_connection_authorized_passkey"
             )

    assert %{
             "client_id" => ^client_id,
             "credential_id" => credential_id,
             "granted_scope" => granted
           } = Jason.decode!(passkey_audit.target)

    assert credential_id == passkey.credential_id
    assert scopes(granted) == scopes(["time:read", "mcp:read", "email:send", "alpaca:trade"])
  end

  test "scope preset fields are presentation-only and grant no passkey authority" do
    enroll_signing_key!()
    client_id = register_client("forged-passkey-preset")
    {_verifier, params} = pkce_params(client_id, "time:read email:send")
    id = stage!(params)

    prepared =
      console_post("/oauth/authorize/#{id}/prepare", %{
        "scope_preset" => "all",
        "grant_all" => "true"
      })

    selected = prepared |> html_response(200) |> selected_scope_block()
    assert selected =~ "no scopes selected"
    assert Repo.get!(AuthorizationRequest, id).selected_scope == ""
  end

  test "enrolled passkeys disable owner-password fallback" do
    enroll_signing_key!()
    client_id = register_client("no-fallback")
    {_verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    conn =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read"]
      })

    body = html_response(conn, 403)
    assert body =~ "owner-password fallback is disabled"
    refute body =~ "code="
    assert {:ok, row} = AuthorizationRequests.get(id)
    assert row.status == "pending"
  end

  test "private consent and callback handoff escape dangerous client metadata" do
    redirect_uri =
      ~s|https://client.example/callback?next=</script><script>alert("handoff")</script>|

    client_id =
      register_client("Client <script>alert('client')</script>", [redirect_uri])

    {verifier, params} =
      pkce_params(client_id, "time:read", %{
        "state" => "st<script>",
        "redirect_uri" => redirect_uri
      })

    id = stage!(params)
    body = console_get("/oauth/authorize/#{id}") |> html_response(200)

    assert body =~ "Client &lt;script&gt;alert(&#39;client&#39;)&lt;/script&gt;"
    assert body =~ "time:read"

    assert body =~
             ~s|https://client.example/callback?next=&lt;/script&gt;&lt;script&gt;alert(&quot;handoff&quot;)&lt;/script&gt;|

    refute body =~ "<script>alert('client')</script>"
    refute body =~ ~s|?next=</script><script>|
    refute body =~ "st<script>"

    approved =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read"]
      })

    handoff_body = html_response(approved, 200)

    location =
      callback_from_continue_page(approved,
        redirect_uri: redirect_uri,
        refute_leaks: [client_id, params["code_challenge"], @owner_password]
      )

    refute handoff_body =~ ~s|</script><script>alert("handoff")</script>|
    assert handoff_body =~ ~S|\u003C\/script>\u003Cscript>alert(\"handoff\")\u003C\/script>|

    code = code_from_redirect(location)
    assert exchange_code(client_id, verifier, code, redirect_uri)["scope"] == "time:read"
  end

  test "private approval ignores OAuth params submitted after staging" do
    client_id = register_client("server-side-row")
    {verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    approved =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read"],
        "client_id" => "attacker",
        "redirect_uri" => "https://attacker.example/cb",
        "code_challenge" => "attacker-challenge",
        "state" => "attacker-state"
      })

    location =
      callback_from_continue_page(approved,
        redirect_uri: @redirect_uri,
        refute_leaks: ["attacker", "attacker-challenge", "attacker-state"]
      )

    assert String.starts_with?(location, @redirect_uri)
    assert location =~ "state=st"
    refute location =~ "attacker"

    code = code_from_redirect(location)
    assert exchange_code(client_id, verifier, code)["scope"] == "time:read"
  end

  test "malformed passkey assertion keeps selected sensitive scopes and receives a fresh challenge" do
    enroll_signing_key!()
    client_id = register_client("fresh-challenge")
    {_verifier, params} = pkce_params(client_id, "time:read email:send bank:read")
    id = stage!(params)

    assert html_response(
             console_post("/oauth/authorize/#{id}/prepare", %{
               "grant_scopes" => ["time:read", "email:send", "bank:read"]
             }),
             200
           )

    first_challenge = Repo.get!(AuthorizationRequest, id).challenge

    retry =
      console_post("/oauth/authorize/#{id}/passkey", %{
        "credential_id" => "not-base64url",
        "authenticator_data" => "nope",
        "signature" => "bad",
        "client_data_json" => "bad"
      })

    body = html_response(retry, 401)
    assert body =~ "Passkey verification failed or expired"
    second = Repo.get!(AuthorizationRequest, id)
    assert second.status == "prepared"
    assert scopes(second.selected_scope) == scopes(["time:read", "email:send", "bank:read"])
    assert is_binary(second.challenge)
    refute second.challenge == first_challenge
  end

  test "passkey assertion replay cannot issue a second code" do
    passkey = enroll_signing_key!()
    client_id = register_client("replay")
    {verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    console_post("/oauth/authorize/#{id}/prepare", %{"grant_scopes" => ["time:read"]})
    row = Repo.get!(AuthorizationRequest, id)
    challenge = Mcp.Webauthn.authentication_challenge(row.challenge)
    assertion = signed_assertion(challenge, passkey.raw_id, passkey.private_key, 1)

    first_code =
      console_post("/oauth/authorize/#{id}/passkey", assertion)
      |> callback_from_continue_page(
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"]]
      )
      |> code_from_redirect()

    assert exchange_code(client_id, verifier, first_code)["scope"] == "time:read"

    replay = console_post("/oauth/authorize/#{id}/passkey", assertion)
    assert html_response(replay, 410) =~ "Authorization unavailable"
  end

  test "denial resolves the request and redirects without a code" do
    client_id = register_client("denial")
    {_verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    denied = console_post("/oauth/authorize/#{id}/deny", %{})

    location =
      callback_from_continue_page(denied,
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"]]
      )

    assert location =~ "error=access_denied"
    refute location =~ "code="
    assert Repo.get!(AuthorizationRequest, id).status == "denied"

    refute ApprovalsRepo.get_by(ConsoleAuditEntry, action: "oauth_connection_denied")

    assert html_response(console_get("/oauth/authorize/#{id}"), 410) =~
             "Authorization unavailable"
  end

  test "expired and unknown ids render the same generic unavailable page" do
    client_id = register_client("expired")
    {_verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    Repo.get!(AuthorizationRequest, id)
    |> Ecto.Changeset.change(%{expires_at: Auth.now() - 1})
    |> Repo.update!()

    expired = console_get("/oauth/authorize/#{id}")
    unknown = console_get("/oauth/authorize/not-a-real-request")

    assert expired.status == 410
    assert unknown.status == 410
    assert expired.resp_body =~ "Authorization unavailable"
    assert unknown.resp_body =~ "Authorization unavailable"
    refute expired.resp_body =~ id
    refute unknown.resp_body =~ "not-a-real-request"
  end

  test "Console OAuth POST routes enforce CSRF" do
    client_id = register_client("csrf")
    {_verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      build_conn()
      |> enforce_csrf()
      |> dispatch(@console_endpoint, :post, "/oauth/authorize/#{id}/deny", %{})
    end
  end

  test "public and Console OAuth routes remain separated" do
    client_id = register_client("routes")
    {_verifier, params} = pkce_params(client_id, "time:read")
    id = stage!(params)

    assert get(build_conn(), "/oauth/authorize/#{id}").status == 404
    assert dispatch(build_conn(), @console_endpoint, :post, "/oauth/token", %{}).status == 404
  end

  test "zero-passkey password bootstrap strips sensitive scopes from the issued code" do
    client_id = register_client("sensitive-password")
    {verifier, params} = pkce_params(client_id, "time:read email:send bank:read")
    id = stage!(params)

    page = console_get("/oauth/authorize/#{id}") |> html_response(200)
    assert page =~ "No passkey is enrolled"
    assert page =~ "Sensitive scopes require an enrolled passkey"
    assert_scope_presets_present(page)
    assert_scope_disabled(page, "email:send")
    assert_scope_disabled(page, "bank:read")

    code =
      console_post("/oauth/authorize/#{id}/password", %{
        "password" => @owner_password,
        "grant_scopes" => ["time:read", "email:send", "bank:read"]
      })
      |> callback_from_continue_page(
        redirect_uri: @redirect_uri,
        refute_leaks: [client_id, params["code_challenge"], @owner_password]
      )
      |> code_from_redirect()

    assert exchange_code(client_id, verifier, code)["scope"] == "time:read"
  end

  defp register_client(name, redirect_uris \\ nil) do
    redirect_uris =
      redirect_uris ||
        [
          @redirect_uri,
          "https://claude.ai/api/mcp/auth_callback?next=<script>"
        ]

    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post("/oauth/register", %{
      "client_name" => name,
      "redirect_uris" => redirect_uris,
      "grant_types" => ["authorization_code", "refresh_token"],
      "token_endpoint_auth_method" => "none"
    })
    |> json_response(201)
    |> Map.fetch!("client_id")
  end

  defp pkce_params(client_id, scope, overrides \\ %{}) do
    verifier = :crypto.strong_rand_bytes(40) |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    params =
      Map.merge(
        %{
          "response_type" => "code",
          "client_id" => client_id,
          "redirect_uri" => @redirect_uri,
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "state" => "st",
          "resource" => Mcp.Auth.Config.issuer() <> "/mcp",
          "scope" => scope
        },
        overrides
      )

    {verifier, params}
  end

  defp stage!(params) do
    build_conn()
    |> get("/oauth/authorize", params)
    |> redirected_to(302)
    |> opaque_id()
  end

  defp console_get(path), do: dispatch(build_conn(), @console_endpoint, :get, path)

  defp console_post(path, params) do
    build_conn()
    |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
    |> dispatch(@console_endpoint, :post, path, params)
  end

  defp opaque_id(location) do
    prefix = "https://console.test/oauth/authorize/"
    assert String.starts_with?(location, prefix)
    id = String.replace_prefix(location, prefix, "")
    assert id =~ ~r/^[A-Za-z0-9_-]+$/
    id
  end

  defp code_from_redirect(location) do
    location
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
    |> Map.fetch!("code")
  end

  defp exchange_code(client_id, verifier, code, redirect_uri \\ @redirect_uri) do
    build_conn()
    |> post("/oauth/token", %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => redirect_uri,
      "client_id" => client_id,
      "code_verifier" => verifier,
      "resource" => Mcp.Auth.Config.issuer() <> "/mcp"
    })
    |> json_response(200)
  end

  defp callback_from_continue_page(conn, opts) do
    redirect_uri = Keyword.fetch!(opts, :redirect_uri)
    refute_leaks = Keyword.get(opts, :refute_leaks, [])

    body = html_response(conn, 200)

    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "form-action 'self'"
    assert csp =~ "base-uri 'none'"
    assert csp =~ "object-src 'none'"
    assert [nonce] = Regex.run(~r/script-src [^;]*'nonce-([^']+)'/, csp, capture: :all_but_first)
    assert body =~ ~s(<script nonce="#{nonce}">)

    assert body =~ ~s(id="oauth-client-continue")
    assert body =~ "window.location.replace"
    refute body =~ ~s(<form)
    refute body =~ ~s(action="#{redirect_uri})

    location = oauth_callback_from_html(body)
    assert String.starts_with?(location, redirect_uri)
    assert body =~ html_escape(location)

    for value <- refute_leaks do
      refute body =~ value
    end

    location
  end

  defp html_escape(value), do: value |> to_string() |> Plug.HTML.html_escape() |> to_string()

  defp selected_scope_block(html) do
    [_, selected] =
      Regex.run(~r/<div id="oauth-selected-scopes"[^>]*>(.*?)<\/div>/s, html)

    selected
  end

  defp assert_scope_enabled(html, scope) do
    assert html =~ ~s(value="#{scope}")
    refute html =~ ~r/value="#{Regex.escape(scope)}"[^>]*disabled/
  end

  defp assert_scope_disabled(html, scope) do
    assert html =~ ~r/value="#{Regex.escape(scope)}"[^>]*disabled/
  end

  defp assert_scope_presets_present(html) do
    assert html =~ ~s(class="scope-presets" role="group" aria-label="Scope selection presets")
    assert html =~ ~s(id="oauth-scope-list")

    for {id, label} <- [
          {"oauth-select-all-read", "all read"},
          {"oauth-select-all-write", "all write"},
          {"oauth-select-all", "all"}
        ] do
      assert [button] =
               Regex.run(~r/<button[^>]*id="#{id}"[^>]*>#{label}<\/button>/, html)

      assert button =~ ~s(type="button")
      assert button =~ ~s(aria-controls="oauth-scope-list")
      refute button =~ ~s(name="grant_scopes[]")
    end

    assert html =~
             ~s(id="oauth-scope-selection-status" class="scope-selection-status" role="status" aria-live="polite")

    assert html =~ "return !node.disabled;"
    assert html =~ "if (predicate(node)) node.checked = true;"
    refute html =~ ~s(name="scope_preset")
    refute html =~ ~s(name="grant_all")
  end

  defp assert_scope_preset_class(html, scope, scope_class) do
    assert html =~
             ~r/<input(?=[^>]*value="#{Regex.escape(scope)}")(?=[^>]*data-scope-class="#{scope_class}")[^>]*>/
  end

  defp scopes(scope) when is_binary(scope), do: scope |> String.split(" ", trim: true) |> scopes()
  defp scopes(scope_list), do: MapSet.new(scope_list)

  defp enforce_csrf(conn),
    do: %{conn | private: Map.delete(conn.private, :plug_skip_csrf_protection)}
end
