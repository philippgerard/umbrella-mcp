defmodule McpWeb.OauthErrorsTest do
  @moduledoc """
  The OAuth 2.1 AS error matrix — the deny/validation paths the happy-path
  end-to-end flow (oauth_mcp_flow_test) doesn't exercise: discovery doc shape,
  DCR redirect-uri validation, token-endpoint grant errors, and authorize-endpoint
  client/redirect/PKCE/consent rejections. These are the public attack surface, so
  the failure modes are pinned, not just the success path.
  """
  use McpWeb.ConnCase, async: false

  @owner_password "devpassword"
  @redirect_uri "https://claude.ai/api/mcp/auth_callback"
  @console_endpoint McpWeb.ConsoleEndpoint

  defp register_client(redirect_uri \\ @redirect_uri) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post("/oauth/register", %{
      "client_name" => "err-test",
      "redirect_uris" => [redirect_uri],
      "grant_types" => ["authorization_code", "refresh_token"],
      "token_endpoint_auth_method" => "none"
    })
    |> json_response(201)
    |> Map.fetch!("client_id")
  end

  describe "discovery" do
    test "protected-resource metadata advertises the resource + AS + scopes", %{conn: conn} do
      body = conn |> get("/.well-known/oauth-protected-resource/mcp") |> json_response(200)
      assert String.ends_with?(body["resource"], "/mcp")
      assert is_list(body["authorization_servers"]) and body["authorization_servers"] != []
      assert "mcp:read" in body["scopes_supported"]
    end

    test "authorization-server metadata advertises endpoints + mandates PKCE S256", %{conn: conn} do
      body = conn |> get("/.well-known/oauth-authorization-server") |> json_response(200)
      assert is_binary(body["issuer"])
      assert body["token_endpoint"] =~ "/oauth/token"
      assert body["authorization_endpoint"] =~ "/oauth/authorize"
      assert "S256" in body["code_challenge_methods_supported"]
      assert "offline_access" in body["scopes_supported"]

      protected =
        build_conn() |> get("/.well-known/oauth-protected-resource/mcp") |> json_response(200)

      refute "offline_access" in protected["scopes_supported"]
    end

    test "discovery is CORS-open (connectors fetch it cross-origin)", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-protected-resource")
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    end
  end

  describe "dynamic client registration" do
    test "registers a client with https redirect URIs", %{conn: conn} do
      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{"redirect_uris" => [@redirect_uri]})
        |> json_response(201)

      assert is_binary(body["client_id"])
      assert body["redirect_uris"] == [@redirect_uri]
      refute Map.has_key?(body, "client_name")
      refute Map.has_key?(body, "scope")
      refute Enum.any?(body, fn {_key, value} -> is_nil(value) end)
    end

    test "round-trips explicit optional string metadata without null placeholders", %{conn: conn} do
      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{
          "client_name" => "standards-client",
          "redirect_uris" => [@redirect_uri],
          "scope" => "time:read mcp:read"
        })
        |> json_response(201)

      assert body["client_name"] == "standards-client"
      assert body["scope"] == "time:read mcp:read"
      refute Enum.any?(body, fn {_key, value} -> is_nil(value) end)
    end

    test "rejects a missing redirect_uris with invalid_redirect_uri", %{conn: conn} do
      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{"client_name" => "no-uris"})
        |> json_response(400)

      assert body["error"] == "invalid_redirect_uri"
    end

    test "rejects a non-loopback http redirect_uri", %{conn: conn} do
      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{"redirect_uris" => ["http://evil.example.com/cb"]})
        |> json_response(400)

      assert body["error"] == "invalid_redirect_uri"
    end

    test "rejects oversized metadata with 400 invalid_client_metadata", %{conn: conn} do
      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{
          "redirect_uris" => [@redirect_uri],
          "client_name" => String.duplicate("n", 513)
        })
        |> json_response(400)

      assert body["error"] == "invalid_client_metadata"

      body =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{
          "redirect_uris" => [@redirect_uri],
          "grant_types" => [String.duplicate("g", 1_000_000)]
        })
        |> json_response(400)

      assert body["error"] == "invalid_client_metadata"
    end

    test "returns a retryable 503 when pending-registration capacity is full", %{conn: conn} do
      put_mcp_env(:oauth_dcr_max_pending_clients, 1)

      conn
      |> put_req_header("content-type", "application/json")
      |> post("/oauth/register", %{"redirect_uris" => [@redirect_uri]})
      |> json_response(201)

      saturated =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{"redirect_uris" => [@redirect_uri]})

      assert saturated.status == 503
      assert get_resp_header(saturated, "retry-after") == ["3600"]
      assert get_resp_header(saturated, "cache-control") == ["no-store"]
      assert json_response(saturated, 503) == %{"error" => "temporarily_unavailable"}
    end

    test "invalid registration metadata remains a 400 when capacity is full", %{conn: conn} do
      put_mcp_env(:oauth_dcr_max_pending_clients, 1)

      conn
      |> put_req_header("content-type", "application/json")
      |> post("/oauth/register", %{"redirect_uris" => [@redirect_uri]})
      |> json_response(201)

      invalid_metadata =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{
          "redirect_uris" => [@redirect_uri],
          "client_name" => String.duplicate("n", 513)
        })

      assert invalid_metadata.status == 400
      assert get_resp_header(invalid_metadata, "retry-after") == []
      assert json_response(invalid_metadata, 400) == %{"error" => "invalid_client_metadata"}

      invalid_redirect =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", %{"redirect_uris" => ["http://evil.example.com/cb"]})

      assert invalid_redirect.status == 400
      assert get_resp_header(invalid_redirect, "retry-after") == []

      assert json_response(invalid_redirect, 400) == %{
               "error" => "invalid_redirect_uri",
               "error_description" =>
                 "redirect_uris is required and must contain https (or loopback http) URIs"
             }
    end
  end

  describe "token endpoint" do
    test "unsupported grant_type -> 400 unsupported_grant_type", %{conn: conn} do
      assert conn
             |> post("/oauth/token", %{"grant_type" => "client_credentials"})
             |> json_response(400)
             |> Map.get("error") == "unsupported_grant_type"
    end

    test "a missing grant_type -> 400 unsupported_grant_type", %{conn: conn} do
      assert conn |> post("/oauth/token", %{}) |> json_response(400) |> Map.get("error") ==
               "unsupported_grant_type"
    end

    test "an unknown authorization code -> 400 invalid_grant", %{conn: conn} do
      client_id = register_client()

      body =
        conn
        |> post("/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => "definitely-not-a-real-code",
          "redirect_uri" => @redirect_uri,
          "client_id" => client_id,
          "code_verifier" => "x"
        })
        |> json_response(400)

      assert body["error"] == "invalid_grant"
    end

    test "an unknown refresh token -> 400 invalid_grant", %{conn: conn} do
      client_id = register_client()

      body =
        conn
        |> post("/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => "not-a-real-refresh",
          "client_id" => client_id
        })
        |> json_response(400)

      assert body["error"] == "invalid_grant"
    end
  end

  describe "authorize endpoint" do
    test "an unknown client_id -> 400 invalid_request", %{conn: conn} do
      body =
        conn
        |> get("/oauth/authorize", %{
          "response_type" => "code",
          "client_id" => "ghost",
          "redirect_uri" => @redirect_uri
        })
        |> json_response(400)

      assert body["error"] == "invalid_request"
      assert body["error_description"] =~ "client_id"
    end

    test "a redirect_uri not registered for the client -> 400 invalid_request", %{conn: conn} do
      client_id = register_client()

      body =
        conn
        |> get("/oauth/authorize", %{
          "response_type" => "code",
          "client_id" => client_id,
          "redirect_uri" => "https://attacker.example.com/steal"
        })
        |> json_response(400)

      assert body["error"] == "invalid_request"
      assert body["error_description"] =~ "redirect_uri"
    end

    test "a non-code response_type redirects back with unsupported_response_type", %{conn: conn} do
      client_id = register_client()

      conn =
        get(conn, "/oauth/authorize", %{
          "response_type" => "token",
          "client_id" => client_id,
          "redirect_uri" => @redirect_uri,
          "code_challenge" => "abc",
          "code_challenge_method" => "S256",
          "state" => "st"
        })

      loc = redirected_to(conn, 302)
      assert loc =~ "error=unsupported_response_type"
      assert loc =~ "state=st"
    end

    test "a missing PKCE challenge redirects back with invalid_request", %{conn: conn} do
      client_id = register_client()

      conn =
        get(conn, "/oauth/authorize", %{
          "response_type" => "code",
          "client_id" => client_id,
          "redirect_uri" => @redirect_uri,
          "state" => "st"
        })

      assert redirected_to(conn, 302) =~ "error=invalid_request"
    end

    test "denying consent redirects back with access_denied (no code minted)" do
      client_id = register_client()
      id = stage_authorization_request(client_id)

      conn = console_post("/oauth/authorize/#{id}/deny", %{})

      loc = oauth_callback_from_continue_page(conn)
      assert loc =~ "error=access_denied"
      refute loc =~ "code="
    end

    test "a wrong owner password re-renders consent with an error (no redirect)" do
      client_id = register_client()
      id = stage_authorization_request(client_id)

      conn =
        console_post("/oauth/authorize/#{id}/password", %{
          "password" => "wrong-#{@owner_password}",
          "grant_scopes" => ["mcp:read"]
        })

      assert html_response(conn, 401) =~ "Incorrect password"
    end
  end

  defp stage_authorization_request(client_id) do
    conn =
      get(build_conn(), "/oauth/authorize", %{
        "response_type" => "code",
        "client_id" => client_id,
        "redirect_uri" => @redirect_uri,
        "code_challenge" => "abc",
        "code_challenge_method" => "S256",
        "state" => "st"
      })

    "https://console.test/oauth/authorize/" <> id = redirected_to(conn, 302)
    id
  end

  defp console_post(path, params) do
    build_conn()
    |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
    |> dispatch(@console_endpoint, :post, path, params)
  end

  defp put_mcp_env(key, value) do
    previous = Application.fetch_env(:mcp, key)
    Application.put_env(:mcp, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous_value} -> Application.put_env(:mcp, key, previous_value)
        :error -> Application.delete_env(:mcp, key)
      end
    end)
  end
end
