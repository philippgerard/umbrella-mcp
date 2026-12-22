defmodule McpWeb.PlugsTest do
  @moduledoc """
  Unit tests for the HTTP-boundary plugs (security perimeter): the /mcp bearer
  gate, the upload-token gate, the Console session gate, the CSP header, and the
  fixed-window rate limiter. These guard the internet-facing surface, so each
  plug's deny path is exercised explicitly, not just the happy path.
  """
  use McpWeb.ConnCase, async: false

  @apple_health_token String.duplicate("a", 32)

  # Restore a global app-env key after a test that mutates it.
  defp with_env(key, value) do
    prev = Application.get_env(:mcp, key)
    Application.put_env(:mcp, key, value)

    on_exit(fn ->
      if prev == nil,
        do: Application.delete_env(:mcp, key),
        else: Application.put_env(:mcp, key, prev)
    end)
  end

  describe "Csp" do
    test "emits a per-request nonce and a restrictive policy", %{conn: conn} do
      conn = McpWeb.Plugs.Csp.call(conn, [])
      nonce = conn.assigns.csp_nonce
      [csp] = get_resp_header(conn, "content-security-policy")

      assert is_binary(nonce) and byte_size(nonce) > 0
      assert csp =~ "script-src 'self' 'nonce-#{nonce}'"
      assert csp =~ "default-src 'self'"
      assert csp =~ "frame-ancestors 'none'"
      assert csp =~ "object-src 'none'"
      assert csp =~ "base-uri 'none'"
      # The whole point: scripts are nonce-gated, never unsafe-inline, so rendered
      # tool data can't execute even if an escaping path regresses.
      refute csp =~ "script-src 'unsafe-inline'"
      refute csp =~ "script-src 'self' 'unsafe-inline'"
    end

    test "the nonce is fresh on every request" do
      n1 = McpWeb.Plugs.Csp.call(build_conn(), []).assigns.csp_nonce
      n2 = McpWeb.Plugs.Csp.call(build_conn(), []).assigns.csp_nonce
      assert n1 != n2
    end

    test "the public OAuth browser pipeline emits the application CSP", %{conn: conn} do
      conn = get(conn, "/oauth/authorize")
      assert [_policy] = get_resp_header(conn, "content-security-policy")
    end
  end

  describe "RequireConsoleAuth" do
    test "passes an authenticated session through" do
      conn =
        build_conn()
        |> init_test_session(%{console_authed: true})
        |> McpWeb.Console.RequireConsoleAuth.call([])

      refute conn.halted
    end

    test "redirects an unauthenticated session to /login and halts" do
      conn =
        build_conn()
        |> Map.put(:request_path, "/approvals/request-123")
        |> init_test_session(%{})
        |> McpWeb.Console.RequireConsoleAuth.call([])

      assert conn.halted
      assert redirected_to(conn) == "/login"
      assert get_session(conn, :console_return_to) == "/approvals/request-123"
    end
  end

  describe "RequireUploadToken" do
    test "503 (fail-closed) when no token is configured" do
      with_env(:image_upload_token, nil)
      conn = McpWeb.RequireUploadToken.call(build_conn(), [])
      assert conn.status == 503 and conn.halted
    end

    test "401 on a missing or wrong bearer" do
      with_env(:image_upload_token, "right-token")

      assert McpWeb.RequireUploadToken.call(build_conn(), []).status == 401

      wrong =
        build_conn()
        |> put_req_header("authorization", "Bearer wrong-token")
        |> McpWeb.RequireUploadToken.call([])

      assert wrong.status == 401 and wrong.halted
    end

    test "passes the right bearer through without sending a response" do
      with_env(:image_upload_token, "right-token")

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer right-token")
        |> McpWeb.RequireUploadToken.call([])

      refute conn.halted
      assert conn.status == nil
    end
  end

  describe "RequireMcpAuth" do
    test "401 + WWW-Authenticate (resource_metadata, no error) when the bearer is missing" do
      conn = McpWeb.RequireMcpAuth.call(build_conn(), [])
      assert conn.status == 401 and conn.halted
      [www] = get_resp_header(conn, "www-authenticate")
      assert www =~ "resource_metadata="
      # "missing" is not "invalid" — no error code on an absent credential.
      refute www =~ "error="
    end

    test "401 invalid_token on a malformed/unknown bearer" do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer not-a-real-token")
        |> McpWeb.RequireMcpAuth.call([])

      assert conn.status == 401
      [www] = get_resp_header(conn, "www-authenticate")
      assert www =~ ~s(error="invalid_token")
    end

    test "a valid service token resolves to scoped claims (assigned, not halted)" do
      {:ok, %{token: token}} = Mcp.Auth.ServiceTokens.create("plug-test", ["time:read"])

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> McpWeb.RequireMcpAuth.call([])

      refute conn.halted
      assert conn.assigns.mcp_auth.scope == "time:read"
      assert conn.assigns.mcp_auth.sub == "service:plug-test"
    end
  end

  describe "PreBodyGate" do
    test "rejects a declared oversized document before parsing", %{conn: conn} do
      with_env(:doc_upload_token, "right-token")

      conn =
        conn
        |> Map.put(:method, "POST")
        |> Map.put(:request_path, "/upload-document")
        |> put_req_header("authorization", "Bearer right-token")
        |> put_req_header(
          "content-length",
          Integer.to_string(Mcp.Documents.max_bytes() + 1)
        )
        |> McpWeb.Plugs.PreBodyGate.call([])

      assert conn.status == 413
      assert conn.halted
    end

    test "the endpoint denies an upload bearer before malformed multipart is parsed" do
      with_env(:doc_upload_token, "right-token")
      with_env(:rate_limit_enabled, false)

      conn =
        build_conn(:post, "/upload-document", "not-a-multipart-body")
        |> put_req_header("content-type", "multipart/form-data; boundary=missing")
        |> McpWeb.Endpoint.call([])

      assert conn.status == 401
      assert conn.halted
    end

    test "the endpoint denies MCP bearer auth before malformed JSON is parsed" do
      conn =
        build_conn(:post, "/mcp", "{")
        |> put_req_header("content-type", "application/json")
        |> McpWeb.Endpoint.call([])

      assert conn.status == 401
      assert conn.halted
    end

    test "the Apple Health endpoint denies its bearer before malformed JSON is parsed" do
      with_env(:apple_health_ingest_token, @apple_health_token)

      for path <- [
            "/health/apple/batches",
            "/health/apple/batches/",
            "/health//apple/batches"
          ] do
        conn =
          build_conn(:post, path, "{")
          |> put_req_header("content-type", "application/json")
          |> McpWeb.Endpoint.call([])

        assert conn.status == 401
        assert conn.halted
      end

      series_conn =
        build_conn(:put, "/health/apple/series/chunks", "{")
        |> put_req_header("content-type", "application/json")
        |> McpWeb.Endpoint.call([])

      assert series_conn.status == 401
      assert series_conn.halted
    end

    test "the Apple Health endpoint rejects a declared oversized batch before parsing" do
      with_env(:apple_health_ingest_token, @apple_health_token)

      conn =
        build_conn()
        |> Map.put(:method, "POST")
        |> Map.put(:request_path, "/health/apple/batches")
        |> put_req_header("authorization", "Bearer #{@apple_health_token}")
        |> put_req_header(
          "content-length",
          Integer.to_string(McpWeb.Plugs.BodyParsers.max_bytes("/health/apple/batches") + 1)
        )
        |> McpWeb.Plugs.PreBodyGate.call([])

      assert conn.status == 413
      assert conn.halted

      series_conn =
        build_conn(:put, "/health/apple/series/chunks", "")
        |> put_req_header("authorization", "Bearer #{@apple_health_token}")
        |> put_req_header(
          "content-length",
          Integer.to_string(McpWeb.Plugs.BodyParsers.max_bytes("/health/apple/series/chunks") + 1)
        )
        |> McpWeb.Plugs.PreBodyGate.call([])

      assert series_conn.status == 413
      assert series_conn.halted
    end

    test "the Scalable handoff is bounded and throttled before form parsing" do
      with_env(:rate_limit_enabled, true)
      max_bytes = McpWeb.Plugs.BodyParsers.max_bytes("/oauth/scalable/complete")

      oversized =
        build_conn(:post, "/oauth/scalable/complete", "")
        |> put_req_header("content-length", Integer.to_string(max_bytes + 1))
        |> McpWeb.Plugs.PreBodyGate.call([])

      assert oversized.status == 413
      assert oversized.halted

      allowed =
        build_conn(:post, "/oauth/scalable/complete", "")
        |> put_req_header("content-length", Integer.to_string(max_bytes))
        |> McpWeb.Plugs.PreBodyGate.call([])

      refute allowed.halted
      assert :oauth_provider in allowed.private.mcp_pre_body_rate_limits
      assert max_bytes < McpWeb.Plugs.BodyParsers.max_bytes("/oauth/scalable/callback")
    end

    test "normalized Apple Health path aliases retain the pre-body rate-limit marker" do
      with_env(:apple_health_ingest_token, @apple_health_token)
      with_env(:rate_limit_enabled, true)

      for path <- ["/health/apple/batches/", "/health//apple/batches"] do
        conn =
          build_conn(:post, path, "{}")
          |> put_req_header("authorization", "Bearer #{@apple_health_token}")
          |> McpWeb.Plugs.PreBodyGate.call([])

        refute conn.halted
        assert :apple_health_ingest in conn.private.mcp_pre_body_rate_limits
      end

      series_conn =
        build_conn(:put, "/health/apple/series/chunks", "{}")
        |> put_req_header("authorization", "Bearer #{@apple_health_token}")
        |> McpWeb.Plugs.PreBodyGate.call([])

      refute series_conn.halted
      assert :apple_health_ingest in series_conn.private.mcp_pre_body_rate_limits
    end

    test "normalized document upload aliases retain the dedicated body limit" do
      conn = build_conn(:post, "/upload-document/", "")
      assert McpWeb.Plugs.BodyParsers.max_bytes(conn) == Mcp.Documents.max_bytes()
    end

    test "the endpoint pre-authenticates forwarded MCP subpaths before parsing" do
      conn =
        build_conn(:post, "/mcp/session", "{")
        |> put_req_header("content-type", "application/json")
        |> McpWeb.Endpoint.call([])

      assert conn.status == 401
      assert conn.halted
    end

    test "a pre-body rate-limit check is not charged again in the Router pipeline" do
      with_env(:rate_limit_enabled, true)
      bucket = :"pre_body_#{System.unique_integer([:positive])}"
      opts = [bucket: bucket, limit: 1, window_ms: 60_000]

      conn =
        build_conn()
        |> McpWeb.Plugs.RateLimit.call(opts)
        |> Plug.Conn.put_private(:mcp_pre_body_rate_limits, [bucket])

      refute McpWeb.Plugs.RateLimit.call(conn, opts).halted
    end
  end

  describe "BodyParsers" do
    # A body shaped like a Health batch: many small records with numeric and
    # short string fields, close to the 7 MB the companion targets.
    defp dense_json_body(target_bytes) do
      record =
        ~s({"uuid":"00000000-0000-4000-8000-000000000000","type":"heart_rate",) <>
          ~s("start":"2026-08-01T09:00:00Z","end":"2026-08-01T09:00:05Z","value":72.5,) <>
          ~s("unit":"count/min","source":{"name":"Example Watch","version":"1.0"},) <>
          ~s("metadata":{"context":1,"indoor":false}})

      count = div(target_bytes, byte_size(record) + 1)
      body = ~s({"records":[) <> Enum.map_join(1..count, ",", fn _ -> record end) <> "]}"
      {body, count}
    end

    defp parse(path, body) do
      build_conn(:post, path, body)
      |> put_req_header("content-type", "application/json")
      |> McpWeb.Plugs.BodyParsers.call(McpWeb.Plugs.BodyParsers.init([]))
    end

    test "the Apple Health batch and MCP routes decode a dense body near the length limit" do
      {body, count} = dense_json_body(7_000_000)
      assert byte_size(body) > 6_900_000
      assert byte_size(body) < McpWeb.Plugs.BodyParsers.max_bytes("/health/apple/batches")

      for path <- ["/health/apple/batches", "/mcp", "/mcp/session"] do
        conn = parse(path, body)
        assert length(conn.body_params["records"]) == count
      end
    end

    test "other routes keep the default decode memory limit" do
      {body, _count} = dense_json_body(7_000_000)

      for path <- ["/oauth/register", "/oauth/token", "/location"] do
        assert_raise Plug.Parsers.RequestTooLargeError, fn -> parse(path, body) end
      end

      # The gate authenticates only POST on the batch path, so no other method
      # may reach the raised limit.
      for method <- [:put, :patch, :delete] do
        assert_raise Plug.Parsers.RequestTooLargeError, fn ->
          build_conn(method, "/health/apple/batches", body)
          |> put_req_header("content-type", "application/json")
          |> McpWeb.Endpoint.call([])
        end
      end

      {small, count} = dense_json_body(200_000)
      assert length(parse("/oauth/register", small).body_params["records"]) == count
    end

    test "the MCP route decodes a large tool argument with many escaped characters" do
      text = String.duplicate(~s(line "quoted"\n\tpath\\name ), 250_000)
      body = Jason.encode!(%{"params" => %{"arguments" => %{"text" => text}}})
      assert byte_size(body) > 7_000_000
      assert byte_size(body) < McpWeb.Plugs.BodyParsers.max_bytes("/mcp")

      assert parse("/mcp", body).body_params["params"]["arguments"]["text"] == text
    end

    test "the MCP route decodes large non-Latin text written as unicode escapes" do
      text = String.duplicate("日本語のテキスト", 160_000)
      body = Jason.encode!(%{"params" => %{"arguments" => %{"text" => text}}}, escape: :unicode)
      assert byte_size(body) > 7_500_000
      assert byte_size(body) < McpWeb.Plugs.BodyParsers.max_bytes("/mcp")

      assert parse("/mcp", body).body_params["params"]["arguments"]["text"] == text
    end

    test "an authenticated batch reaches the controller with a dense body near the limit" do
      with_env(:apple_health_ingest_token, @apple_health_token)
      {body, _count} = dense_json_body(7_000_000)

      conn =
        build_conn(:post, "/health/apple/batches", body)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer #{@apple_health_token}")
        |> McpWeb.Endpoint.call([])

      # Decoded and handed to the controller, which rejects the made-up shape.
      assert conn.status in 400..422
      refute conn.status in [401, 413]
    end

    test "the raised limit still bounds decoding" do
      # A string made only of escapes is denser than any batch or tool argument.
      body = ~s({"text":") <> String.duplicate("\\n", 3_900_000) <> ~s("})
      assert byte_size(body) < McpWeb.Plugs.BodyParsers.max_bytes("/health/apple/batches")

      for path <- ["/health/apple/batches", "/mcp"] do
        assert_raise Plug.Parsers.RequestTooLargeError, fn -> parse(path, body) end
      end
    end

    defp parse_multipart(path, disposition, bytes) do
      body =
        "--limit\r\ncontent-disposition: form-data; #{disposition}\r\n\r\n" <>
          String.duplicate("a", bytes) <> "\r\n--limit--\r\n"

      build_conn(:post, path, body)
      |> put_req_header("content-type", "multipart/form-data; boundary=limit")
      |> McpWeb.Plugs.BodyParsers.call(McpWeb.Plugs.BodyParsers.init([]))
    end

    test "an uploaded file is limited by the path's ceiling, not by Plug's defaults" do
      file = ~s(name="document"; filename="scan.pdf")

      for {path, bytes} <- [{"/upload-document", 20_000_000}, {"/upload", 7_900_000}] do
        conn = parse_multipart(path, file, bytes)
        assert %Plug.Upload{path: upload} = conn.body_params["document"]
        assert File.stat!(upload).size == bytes
      end

      for {path, bytes} <- [
            {"/upload-document", Mcp.Documents.max_bytes() + 1},
            {"/upload", 8_000_001}
          ] do
        assert_raise Plug.Parsers.RequestTooLargeError, fn ->
          parse_multipart(path, file, bytes)
        end
      end
    end

    test "the document path does not extend its file ceiling to in-memory fields" do
      conn = parse_multipart("/upload-document", ~s(name="title"), 900_000)
      assert byte_size(conn.body_params["title"]) == 900_000

      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        parse_multipart("/upload-document", ~s(name="title"), 1_000_001)
      end
    end
  end

  describe "RequireAppleHealthIngestToken" do
    test "treats 1-byte and 31-byte configured credentials as disabled" do
      for length <- [1, 31] do
        token = String.duplicate("x", length)
        with_env(:apple_health_ingest_token, token)

        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer #{token}")
          |> McpWeb.RequireAppleHealthIngestToken.call([])

        assert conn.status == 503
        assert conn.halted
      end
    end

    test "accepts a matching 32-byte configured credential" do
      with_env(:apple_health_ingest_token, @apple_health_token)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{@apple_health_token}")
        |> McpWeb.RequireAppleHealthIngestToken.call([])

      refute conn.halted
      assert conn.status == nil
    end

    test "treats whitespace-bearing configured credentials as disabled" do
      for token <- [
            @apple_health_token <> " ",
            " " <> @apple_health_token,
            String.duplicate("x", 16) <> " " <> String.duplicate("x", 16)
          ] do
        with_env(:apple_health_ingest_token, token)

        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer #{token}")
          |> McpWeb.RequireAppleHealthIngestToken.call([])

        assert conn.status == 503
        assert conn.halted
      end
    end

    test "compares the presented credential exactly without trimming" do
      with_env(:apple_health_ingest_token, @apple_health_token)

      for presented <- [@apple_health_token <> " ", " " <> @apple_health_token] do
        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer #{presented}")
          |> McpWeb.RequireAppleHealthIngestToken.call([])

        assert conn.status == 401
        assert conn.halted
      end
    end
  end

  describe "RateLimit" do
    test "allows up to the limit, then 429s with Retry-After" do
      # Rate limiting is off in the test env (config/test.exs) for determinism —
      # turn it on for this boundary test.
      with_env(:rate_limit_enabled, true)
      bucket = :"plug_test_#{System.unique_integer([:positive])}"
      opts = [bucket: bucket, limit: 2, window_ms: 60_000]

      refute McpWeb.Plugs.RateLimit.call(build_conn(), opts).halted
      refute McpWeb.Plugs.RateLimit.call(build_conn(), opts).halted

      over = McpWeb.Plugs.RateLimit.call(build_conn(), opts)
      assert over.status == 429 and over.halted
      assert [retry] = get_resp_header(over, "retry-after")
      assert String.to_integer(retry) > 0
    end

    test "client_ip ignores X-Forwarded-For unless proxy trust is explicit" do
      with_env(:trust_x_forwarded_for, false)
      conn = put_req_header(build_conn(), "x-forwarded-for", "9.9.9.9, 5.6.7.8")
      assert McpWeb.Plugs.RateLimit.client_ip(conn) == "127.0.0.1"
    end

    test "client_ip takes the right-most X-Forwarded-For entry behind one trusted proxy" do
      with_env(:trust_x_forwarded_for, true)
      conn = put_req_header(build_conn(), "x-forwarded-for", "9.9.9.9, 5.6.7.8")
      assert McpWeb.Plugs.RateLimit.client_ip(conn) == "5.6.7.8"
    end

    test "the disable flag bypasses limiting entirely" do
      with_env(:rate_limit_enabled, false)
      bucket = :"plug_test_#{System.unique_integer([:positive])}"
      opts = [bucket: bucket, limit: 1, window_ms: 60_000]

      for _ <- 1..5 do
        refute McpWeb.Plugs.RateLimit.call(build_conn(), opts).halted
      end
    end
  end
end
