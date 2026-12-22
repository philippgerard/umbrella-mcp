defmodule McpWeb.OauthMcpFlowTest do
  @moduledoc """
  End-to-end proof of the OAuth 2.1 + MCP handshake AND the per-connection scope
  gate (§10.0): discovery -> DCR -> consent (scope selection) -> token (PKCE) ->
  initialize -> scope-filtered tools/list -> tools/call -> refresh rotation ->
  replay detection, plus a scope-subset connection that can't see/call an
  out-of-scope tool.
  """
  use McpWeb.ConnCase, async: false

  import McpWeb.WebauthnSupport

  @owner_password "devpassword"
  @redirect_uri "https://claude.ai/api/mcp/auth_callback"
  @console_endpoint McpWeb.ConsoleEndpoint
  @supported_protocol_versions ~w(2025-03-26 2025-06-18 2025-11-25)
  @alpaca_trade_tools ~w(
    alpaca_place_stock_order
    alpaca_cancel_order
    alpaca_close_position
  )

  test "full handshake + scope gate with both scopes granted" do
    base = Mcp.Auth.Config.issuer()

    # discovery
    prm = build_conn() |> get("/.well-known/oauth-protected-resource/mcp") |> json_response(200)
    assert prm["resource"] == base <> "/mcp"
    assert prm["authorization_servers"] == [base]

    assert MapSet.subset?(
             MapSet.new(["time:read", "mcp:read", "logbook:read", "logbook:write"]),
             MapSet.new(prm["scopes_supported"])
           )

    # unauthenticated /mcp -> 401 + WWW-Authenticate
    unauth = build_conn() |> get("/mcp")
    assert unauth.status == 401
    [www_auth] = get_resp_header(unauth, "www-authenticate")
    assert www_auth =~ ~s(resource_metadata="#{base}/.well-known/oauth-protected-resource/mcp")

    client_id = register_client()
    %{access: access, refresh: refresh} = pair(client_id, ["time:read", "mcp:read"])

    # initialize
    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    init_result = json_response_any(init)["result"]
    assert get_in(init_result, ["serverInfo", "name"]) == "mcp"
    assert init_result["instructions"] == Mcp.Server.server_instructions()
    instructions = init_result["instructions"] |> String.replace(~r/\s+/, " ")
    assert instructions =~ "`mcp_get_context`"
    assert instructions =~ "`persona.session_style.response_habits`"
    assert instructions =~ "Only those four code-owned habits are executable"
    assert instructions =~ "inert compatibility identifiers"
    assert instructions =~ "from the first substantive"
    assert instructions =~ "Apply every applicable habit consistently"
    assert instructions =~ "`session_style.expression`"
    assert instructions =~ "a suppressed expression permits no flourish or humor"

    assert instructions =~
             "Low caps do not by themselves remove structural or role-register habits"

    assert instructions =~ "Do not flatten distinct habits"
    assert instructions =~ "Explicit user tone requests always win"
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # tools/list -> the mcp:read + time:read tools (sorted by name)
    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    tools = json_response_any(list) |> get_in(["result", "tools"])
    names = tools |> Enum.map(& &1["name"]) |> Enum.sort()

    assert names == [
             "mcp_get_context",
             "mcp_whoami",
             "time_convert_time",
             "time_get_current_time"
           ]

    # tools/list carries derived annotations so clients can group by safety class
    whoami = Enum.find(tools, &(&1["name"] == "mcp_whoami"))
    assert whoami["annotations"]["readOnlyHint"] == true

    get_context = Enum.find(tools, &(&1["name"] == "mcp_get_context"))
    assert get_context["annotations"]["readOnlyHint"] == false
    description = get_context["description"] |> String.replace(~r/\s+/, " ")
    assert description =~ "`session_style.response_habits`"
    assert description =~ "active conversation-level presentation directive"
    assert description =~ "Only those four code-owned habits are executable"
    assert description =~ "inert compatibility identifiers"
    assert description =~ "suppressed expression permits neither"
    assert description =~ "Do not flatten distinct habits"
    schema = get_context["inputSchema"]
    assert schema["properties"]["agent"]["type"] == "string"
    refute "agent" in (schema["required"] || [])

    # tools/call both
    call_time =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{"name" => "time_get_current_time", "arguments" => %{}})
      )

    assert [%{"type" => "text", "text" => t}] =
             get_in(json_response_any(call_time), ["result", "content"])

    # now returns zone-aware JSON: {timezone, datetime (ISO 8601 + offset), is_dst}
    assert %{"timezone" => _, "datetime" => dt, "is_dst" => _} = Jason.decode!(t)
    assert dt =~ ~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/

    call_who =
      mcp_post(
        access,
        session_id,
        mcp_request(4, "tools/call", %{"name" => "mcp_whoami", "arguments" => %{}})
      )

    assert [%{"type" => "text", "text" => who}] =
             get_in(json_response_any(call_who), ["result", "content"])

    assert who =~ "subject: owner"
    assert who =~ "time:read" and who =~ "mcp:read"

    # bad token rejected
    assert mcp_post("nope", nil, mcp_request(5, "initialize", initialize_params())).status == 401

    # refresh rotation keeps scopes; new token still works
    refreshed =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh,
        "client_id" => client_id
      })
      |> json_response(200)

    assert refreshed["access_token"] != access

    assert mcp_post(
             refreshed["access_token"],
             nil,
             mcp_request(6, "initialize", initialize_params())
           ).status in [200, 202]

    # An immediate duplicate is invalid but cannot revoke the valid successor.
    assert build_conn()
           |> post("/oauth/token", %{
             "grant_type" => "refresh_token",
             "refresh_token" => refresh,
             "client_id" => client_id
           })
           |> json_response(400)
           |> Map.get("error") == "invalid_grant"

    assert build_conn()
           |> post("/oauth/token", %{
             "grant_type" => "refresh_token",
             "refresh_token" => refreshed["refresh_token"],
             "client_id" => client_id
           })
           |> json_response(200)
           |> Map.fetch!("refresh_token")
           |> is_binary()
  end

  test "persona bootstrap delivers executable session habits over the real transport" do
    persona_owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Persona, shared: true)

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(persona_owner) end)

    client_id = register_client()
    %{access: access} = pair(client_id, ["mcp:read", "persona:read"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{
        "jsonrpc" => "2.0",
        "method" => "notifications/initialized"
      })

    call =
      mcp_post(
        access,
        session_id,
        mcp_request(2, "tools/call", %{
          "name" => "mcp_get_context",
          "arguments" => %{"agent" => "coaching"}
        })
      )

    assert [%{"type" => "text", "text" => payload}] =
             get_in(json_response_any(call), ["result", "content"])

    context = Jason.decode!(payload)
    assert context["identity"]["agent"] == "coaching"

    style = context["persona"]["session_style"]
    assert style["schema_version"] == 2

    assert [opening, register, choices, flourish] = style["response_habits"]

    assert Enum.all?([opening, register, choices, flourish], fn habit ->
             is_binary(habit) and String.ends_with?(habit, ".")
           end)

    assert %{"cap" => cap, "strength" => strength} = style["expression"]
    assert is_number(cap) and cap >= 0.0 and cap <= 1.0
    assert strength in ~w(suppressed restrained noticeable pronounced vivid)
  end

  test "password-bootstrap consent drops sensitive scopes from the code" do
    client_id = register_client()
    base = Mcp.Auth.Config.issuer()
    verifier = :crypto.strong_rand_bytes(40) |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    params = %{
      "response_type" => "code",
      "client_id" => client_id,
      "redirect_uri" => @redirect_uri,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => "st",
      "resource" => base <> "/mcp"
    }

    # the private Console screen says so up front
    page = params |> stage_authorization_request() |> console_authorize_page()
    assert page =~ "Sensitive scopes require an enrolled passkey"
    assert_scope_disabled(page, "email:send")
    assert_scope_disabled(page, "bank:read")
    assert_scope_disabled(page, "parqet:read")
    assert_scope_disabled(page, "parqet:write")
    assert_scope_disabled(page, "alpaca:read")
    assert_scope_disabled(page, "scalable:read")
    assert_scope_disabled(page, "scalable:write")
    assert_scope_disabled(page, "finance:read")

    consent =
      params
      |> stage_authorization_request()
      |> console_password_authorize(%{
        "password" => @owner_password,
        "grant_scopes" => [
          "time:read",
          "bank:read",
          "email:send",
          "parqet:read",
          "parqet:write",
          "alpaca:read",
          "alpaca:trade",
          "scalable:read",
          "scalable:write",
          "finance:read",
          "timeline:read"
        ]
      })

    location = oauth_callback_from_continue_page(consent)

    code =
      location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("code")

    tokens =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "redirect_uri" => @redirect_uri,
        "client_id" => client_id,
        "code_verifier" => verifier,
        "resource" => base <> "/mcp"
      })
      |> json_response(200)

    # every sensitive checkbox was dropped; only the safe scope survives
    assert tokens["scope"] == "time:read"
  end

  test "consent screen groups scopes and disables sensitive controls without passkeys" do
    client_id = register_client()
    base = Mcp.Auth.Config.issuer()
    verifier = :crypto.strong_rand_bytes(40) |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    params = %{
      "response_type" => "code",
      "client_id" => client_id,
      "redirect_uri" => @redirect_uri,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => "st",
      "resource" => base <> "/mcp",
      "scope" => "health:read"
    }

    page = params |> stage_authorization_request() |> console_authorize_page()

    # grouped by context prefix, mirroring the Console scope picker
    assert page =~ "health/"
    assert page =~ "bank/"
    assert_scope_presets_present(page)

    # a safe scope is an ordinary, tickable checkbox
    assert_scope_enabled(page, "health:read")

    # without a passkey, sensitive scopes are visible but cannot be selected
    assert page =~ "Sensitive scopes require an enrolled passkey"
    assert_scope_disabled(page, "email:send")
    assert_scope_disabled(page, "bank:read")
    assert_scope_disabled(page, "parqet:read")
    assert_scope_disabled(page, "parqet:write")
    assert_scope_disabled(page, "alpaca:read")
    assert_scope_disabled(page, "scalable:read")
    assert_scope_disabled(page, "scalable:write")
    assert_scope_disabled(page, "finance:read")
  end

  test "consent screen enables sensitive controls when authorization requires passkey" do
    enroll_signing_key!()
    client_id = register_client()
    base = Mcp.Auth.Config.issuer()
    verifier = :crypto.strong_rand_bytes(40) |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    params = %{
      "response_type" => "code",
      "client_id" => client_id,
      "redirect_uri" => @redirect_uri,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => "st",
      "resource" => base <> "/mcp",
      "scope" =>
        Enum.join(
          [
            "health:read",
            "email:send",
            "bank:read",
            "parqet:read",
            "parqet:write",
            "alpaca:read",
            "scalable:read",
            "scalable:write",
            "finance:read"
          ],
          " "
        )
    }

    page = params |> stage_authorization_request() |> console_authorize_page()

    assert page =~ "A passkey is enrolled"
    assert page =~ "fresh passkey confirmation"
    assert page =~ "including sensitive scopes"
    assert_scope_enabled(page, "health:read")
    assert_scope_enabled(page, "email:send")
    assert_scope_enabled(page, "bank:read")
    assert_scope_enabled(page, "parqet:read")
    assert_scope_enabled(page, "parqet:write")
    assert_scope_enabled(page, "alpaca:read")
    assert_scope_enabled(page, "scalable:read")
    assert_scope_enabled(page, "scalable:write")
    assert_scope_enabled(page, "finance:read")
    assert_scope_presets_present(page)
  end

  defp assert_scope_presets_present(html) do
    assert html =~ ~s(id="oauth-select-all")
    assert html =~ ~s(id="oauth-select-all-read")
    assert html =~ ~s(id="oauth-select-all-write")
    assert html =~ ">all read</button>"
    assert html =~ ">all write</button>"
    assert html =~ ">all</button>"
    assert html =~ ~s(aria-controls="oauth-scope-list")
  end

  test "scope subset: a connection granted only time:read cannot see or call mcp_whoami" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["time:read"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # tools/list -> ONLY time (whoami requires mcp:read, which wasn't granted)
    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    names = json_response_any(list) |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
    assert names == ["time_convert_time", "time_get_current_time"]

    # in-scope call works
    call_time =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{"name" => "time_get_current_time", "arguments" => %{}})
      )

    assert [%{"type" => "text"}] = get_in(json_response_any(call_time), ["result", "content"])

    # out-of-scope call is denied (insufficient_scope), NOT executed
    call_who =
      mcp_post(
        access,
        session_id,
        mcp_request(4, "tools/call", %{"name" => "mcp_whoami", "arguments" => %{}})
      )

    body = json_response_any(call_who)

    refute match?(
             [%{"type" => "text", "text" => "subject:" <> _}],
             get_in(body, ["result", "content"])
           )

    assert body["error"] != nil or get_in(body, ["result", "isError"]) == true
    assert inspect(body) =~ "insufficient_scope"
  end

  test "service token: scope gate is enforced exactly like an OAuth connection" do
    {:ok, %{token: token}} = Mcp.Auth.ServiceTokens.create("ci-bot", ["time:read"])

    init = mcp_post(token, nil, mcp_request(1, "initialize", initialize_params()))
    assert init.status in [200, 202]
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(token, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # tools/list filtered to the token's scope (time:read) — whoami needs mcp:read
    list = mcp_post(token, session_id, mcp_request(2, "tools/list", %{}))

    names =
      json_response_any(list)
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])
      |> Enum.sort()

    assert names == ["time_convert_time", "time_get_current_time"]

    # subject resolves to the named service token
    call_time =
      mcp_post(
        token,
        session_id,
        mcp_request(3, "tools/call", %{"name" => "time_get_current_time", "arguments" => %{}})
      )

    assert [%{"type" => "text"}] = get_in(json_response_any(call_time), ["result", "content"])

    # out-of-scope call is DENIED (the proof the scope is applied, not bypassed)
    call_who =
      mcp_post(
        token,
        session_id,
        mcp_request(4, "tools/call", %{"name" => "mcp_whoami", "arguments" => %{}})
      )

    assert inspect(json_response_any(call_who)) =~ "insufficient_scope"

    # revoking the token denies it at the gate (next call)
    [st] = Mcp.Auth.ServiceTokens.list()
    Mcp.Auth.ServiceTokens.revoke(st.id)
    assert mcp_post(token, nil, mcp_request(5, "initialize", initialize_params())).status == 401
  end

  # The transport's supported-version list is client-visible contract, and it is
  # the thing an anubis upgrade is most likely to move silently. 2025-11-25 also
  # introduces MCP tasks, which every tool here refuses (`task_support` defaults
  # to `:forbidden`), so negotiating it must not advertise a tasks capability.
  test "each session-era protocol version negotiates exactly and omits task augmentation" do
    {:ok, %{token: token}} = Mcp.Auth.ServiceTokens.create("version-bot", ["time:read"])

    assert MapSet.new(Mcp.Server.supported_protocol_versions()) ==
             MapSet.new(["2026-07-28" | @supported_protocol_versions])

    for version <- @supported_protocol_versions do
      init =
        mcp_post(
          token,
          nil,
          mcp_request(1, "initialize", %{
            "protocolVersion" => version,
            "capabilities" => %{},
            "clientInfo" => %{"name" => "umbrella-test", "version" => "0"}
          })
        )

      result = json_response_any(init)["result"]

      assert result["protocolVersion"] == version,
             "#{version} negotiated as #{inspect(result["protocolVersion"])}"

      assert result["serverInfo"]["name"] == "mcp"
      assert result["instructions"] == Mcp.Server.server_instructions()
      refute Map.has_key?(result["capabilities"], "tasks")

      [session_id] = get_resp_header(init, "mcp-session-id")

      initialized =
        mcp_post(
          token,
          session_id,
          %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
          [{"mcp-protocol-version", version}]
        )

      assert initialized.status == 202

      # The scope gate is version-independent.
      names =
        mcp_post(
          token,
          session_id,
          mcp_request(2, "tools/list", %{}),
          [{"mcp-protocol-version", version}]
        )
        |> json_response_any()
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])
        |> Enum.sort()

      assert names == ["time_convert_time", "time_get_current_time"]
    end
  end

  test "post-initialize requests reject an unsupported protocol version header" do
    {:ok, %{token: token}} = Mcp.Auth.ServiceTokens.create("invalid-version-bot", ["time:read"])
    protocol_version = List.first(@supported_protocol_versions)

    init =
      mcp_post(
        token,
        nil,
        mcp_request(1, "initialize", %{
          "protocolVersion" => protocol_version,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "umbrella-test", "version" => "0"}
        })
      )

    assert init.status in [200, 202]
    [session_id] = get_resp_header(init, "mcp-session-id")

    initialized =
      mcp_post(
        token,
        session_id,
        %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
        [{"mcp-protocol-version", protocol_version}]
      )

    assert initialized.status == 202

    unsupported_version = "1900-01-01"

    response =
      mcp_post(
        token,
        session_id,
        mcp_request(2, "tools/list", %{}),
        [{"mcp-protocol-version", unsupported_version}]
      )

    assert response.status == 400

    assert %{
             "error" => %{
               "code" => -32_022,
               "data" => %{"requested" => ^unsupported_version, "supported" => ["2026-07-28"]}
             }
           } = json_response_any(response)
  end

  test "URL elicitation retries return the original receipt without executing or restaging" do
    scopes = ["alpaca:trade", "alpaca:read"]
    {:ok, %{token: token}} = Mcp.Auth.ServiceTokens.create("elicitation-test", scopes)
    {:ok, %{token: other}} = Mcp.Auth.ServiceTokens.create("elicitation-test", scopes)
    name = "alpaca_place_stock_order"
    args = %{"symbol" => "AAPL", "side" => "buy", "qty" => 1}
    version = "2026-07-28"

    headers = [
      {"mcp-protocol-version", version},
      {"mcp-method", "tools/call"},
      {"mcp-name", name}
    ]

    params = %{
      "name" => name,
      "arguments" => args,
      "_meta" => %{
        "io.modelcontextprotocol/protocolVersion" => version,
        "io.modelcontextprotocol/clientCapabilities" => %{"elicitation" => %{"url" => %{}}}
      }
    }

    call = fn bearer, request ->
      bearer
      |> mcp_post(nil, mcp_request(1, "tools/call", request), headers)
      |> json_response_any()
    end

    assert %{
             "result" => %{
               "resultType" => "input_required",
               "requestState" => state,
               "inputRequests" => %{
                 "approval" => %{
                   "method" => "elicitation/create",
                   "params" => %{"mode" => "url", "url" => url}
                 }
               }
             }
           } = call.(token, params)

    [pending] = Mcp.Approvals.list_pending()
    assert url == Mcp.Approvals.approval_url(Mcp.Approvals.get(pending.id))

    for action <- ["accept", "decline", "cancel"] do
      retry =
        Map.merge(params, %{
          "requestState" => state,
          "inputResponses" => %{"approval" => %{"action" => action}}
        })

      assert %{"result" => %{"resultType" => "complete", "content" => [%{"text" => text}]}} =
               call.(token, retry)

      assert Jason.decode!(text)["request_id"] == pending.id
      assert %{"error" => _} = call.(other, retry)
      assert %{"error" => _} = call.(token, put_in(retry, ["arguments", "qty"], 2))
      assert %{"error" => _} = call.(token, Map.delete(retry, "requestState"))
    end

    # A legacy schema can otherwise discard continuation fields and interpret
    # the original arguments as another order.
    init = mcp_post(token, nil, mcp_request(3, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    assert mcp_post(token, session_id, %{
             "jsonrpc" => "2.0",
             "method" => "notifications/initialized"
           }).status == 202

    for markers <- [
          %{"requestState" => state},
          %{"inputResponses" => %{"approval" => %{"action" => "accept"}}}
        ] do
      downgraded = Map.merge(%{"name" => name, "arguments" => args}, markers)

      assert %{"error" => %{"code" => -32_602}} =
               token
               |> mcp_post(session_id, mcp_request(4, "tools/call", downgraded))
               |> json_response_any()
    end

    assert [%{id: id, status: "pending"}] = Mcp.Approvals.list_pending()
    assert id == pending.id

    plain =
      put_in(params, ["_meta", "io.modelcontextprotocol/clientCapabilities"], %{
        "elicitation" => %{"form" => %{}}
      })

    assert %{"result" => %{"resultType" => "complete", "content" => [%{"text" => text}]}} =
             call.(token, plain)

    assert Jason.decode!(text)["status"] == "pending_approval"
  end

  test "a sensitive WRITE tool is invisible and denied without its scope" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["alpaca:read"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # alpaca:read retains the read-only poller but sees NONE of the trade tools
    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    names = json_response_any(list) |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
    assert "alpaca_check_approval_status" in names
    for trade_tool <- @alpaca_trade_tools, do: refute(trade_tool in names)

    # calling it is denied at the gate (insufficient_scope), NOT staged
    call =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{
          "name" => "alpaca_place_stock_order",
          "arguments" => %{"symbol" => "AAPL", "side" => "buy", "qty" => 1}
        })
      )

    body = inspect(json_response_any(call))
    assert body =~ "insufficient_scope"
    refute body =~ "pending_approval"
  end

  test "alpaca:trade exposes every effect tool but alpaca:read is still required to poll" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["alpaca:trade"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    names = json_response_any(list) |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
    for trade_tool <- @alpaca_trade_tools, do: assert(trade_tool in names)
    refute "alpaca_check_approval_status" in names

    call =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{
          "name" => "alpaca_place_stock_order",
          "arguments" => %{"symbol" => "AAPL", "side" => "buy", "qty" => 1}
        })
      )

    [%{"type" => "text", "text" => text}] =
      get_in(json_response_any(call), ["result", "content"])

    pending = Jason.decode!(text)
    assert pending["status"] == "pending_approval"
    assert pending["poll_with"] == "alpaca_check_approval_status"

    poll =
      mcp_post(
        access,
        session_id,
        mcp_request(4, "tools/call", %{
          "name" => pending["poll_with"],
          "arguments" => %{"request_id" => pending["request_id"]}
        })
      )

    assert inspect(json_response_any(poll)) =~ "insufficient_scope"
  end

  test "structured diagnostics are hidden without their sensitive read scope and execute inline when granted" do
    audit_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Audit, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(audit_owner) end)

    {:ok, %{token: plain}} = Mcp.Auth.ServiceTokens.create("plain-bot", ["mcp:read"])

    plain_init = mcp_post(plain, nil, mcp_request(1, "initialize", initialize_params()))
    [plain_session] = get_resp_header(plain_init, "mcp-session-id")

    _ =
      mcp_post(plain, plain_session, %{
        "jsonrpc" => "2.0",
        "method" => "notifications/initialized"
      })

    plain_names =
      mcp_post(plain, plain_session, mcp_request(2, "tools/list", %{}))
      |> json_response_any()
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])

    refute Enum.any?(plain_names, &String.starts_with?(&1, "diagnostics_"))

    denied =
      mcp_post(
        plain,
        plain_session,
        mcp_request(3, "tools/call", %{
          "name" => "diagnostics_list_sources",
          "arguments" => %{}
        })
      )

    assert inspect(json_response_any(denied)) =~ "insufficient_scope"

    {:ok, %{token: diagnostic}} =
      Mcp.Auth.ServiceTokens.create("diagnostic-bot", ["diagnostics:read"])

    assert {:ok, _tokens} =
             Mcp.Health.Providers.save_tokens(:whoop, %{
               access_token: "test-access-token",
               refresh_token: "test-refresh-token",
               expires_at: System.system_time(:millisecond) + 3_600_000,
               scope:
                 "read:recovery access_token=scope-audit-sensitive " <>
                   "https://example.test/scope?token=scope-query-sensitive"
             })

    diagnostic_init =
      mcp_post(diagnostic, nil, mcp_request(4, "initialize", initialize_params()))

    [diagnostic_session] = get_resp_header(diagnostic_init, "mcp-session-id")

    _ =
      mcp_post(diagnostic, diagnostic_session, %{
        "jsonrpc" => "2.0",
        "method" => "notifications/initialized"
      })

    tools =
      mcp_post(diagnostic, diagnostic_session, mcp_request(5, "tools/list", %{}))
      |> json_response_any()
      |> get_in(["result", "tools"])

    names = Enum.map(tools, & &1["name"])

    assert Enum.sort(names) == [
             "diagnostics_get_source_snapshot",
             "diagnostics_get_sync_failure",
             "diagnostics_list_sources",
             "diagnostics_list_sync_failures"
           ]

    assert Enum.all?(tools, &(&1["annotations"]["readOnlyHint"] == true))

    call =
      mcp_post(
        diagnostic,
        diagnostic_session,
        mcp_request(6, "tools/call", %{
          "name" => "diagnostics_list_sources",
          "arguments" => %{}
        })
      )

    assert [%{"type" => "text", "text" => text}] =
             get_in(json_response_any(call), ["result", "content"])

    assert %{"count" => count, "sources" => sources} = Jason.decode!(text)
    assert count == length(sources)
    assert count > 0
    refute text =~ "scope-audit-sensitive"
    refute text =~ "scope-query-sensitive"
    refute text =~ "?token="
    refute inspect(json_response_any(call)) =~ "pending_approval"

    legacy =
      Mcp.Repos.SyncDiagnostics.insert!(
        Mcp.SyncFailures.Failure.changeset(%Mcp.SyncFailures.Failure{}, %{
          mcp: "health",
          source_id: "whoop",
          resource: "cycles",
          outcome: "failed",
          summary: "access_token=audit-secret",
          errors_json:
            Jason.encode!([
              %{
                "message" => "Bearer result-secret",
                "response_body" => "private provider payload"
              }
            ]),
          error_count: 1,
          occurred_at: System.system_time(:millisecond)
        })
      )

    detail_call =
      mcp_post(
        diagnostic,
        diagnostic_session,
        mcp_request(7, "tools/call", %{
          "name" => "diagnostics_get_sync_failure",
          "arguments" => %{"id" => legacy.id}
        })
      )

    serialized_detail = inspect(json_response_any(detail_call))
    assert serialized_detail =~ "[REDACTED]"
    refute serialized_detail =~ "audit-secret"
    refute serialized_detail =~ "result-secret"
    refute serialized_detail =~ "private provider payload"

    :sys.get_state(Mcp.RequestLog)

    assert Enum.any?(
             Mcp.RequestLog.recent(
               client_id: "service:diagnostic-bot",
               tool: "diagnostics.list_sources"
             ),
             &(&1.scope == "diagnostics:read" and &1.status == "ok")
           )

    [audited_sources | _] =
      Mcp.RequestLog.recent(
        client_id: "service:diagnostic-bot",
        tool: "diagnostics.list_sources"
      )

    refute audited_sources.result_json =~ "scope-audit-sensitive"
    refute audited_sources.result_json =~ "scope-query-sensitive"
    refute audited_sources.result_json =~ "?token="

    [audited_detail | _] =
      Mcp.RequestLog.recent(
        client_id: "service:diagnostic-bot",
        tool: "diagnostics.get_sync_failure"
      )

    refute audited_detail.result_json =~ "audit-secret"
    refute audited_detail.result_json =~ "result-secret"
    refute audited_detail.result_json =~ "private provider payload"
  end

  test "the contacts write tier is invisible and denied with only contacts:read" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["contacts:read"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # contacts:read sees the read tools, NOT the contacts:write update/delete
    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    names = json_response_any(list) |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
    assert "contacts_list" in names
    refute "contacts_update_contact" in names
    refute "contacts_delete_contact" in names

    # calling a write is denied at the gate (insufficient_scope), NOT staged
    call =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{
          "name" => "contacts_update_contact",
          "arguments" => %{"href" => "/x.vcf", "name" => "x"}
        })
      )

    body = inspect(json_response_any(call))
    assert body =~ "insufficient_scope"
    refute body =~ "pending_approval"
  end

  test "a sensitive WRITE tool with its scope STAGES over MCP, never executing inline" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["alpaca:read", "alpaca:trade"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # all sensitive trading tools are visible with alpaca:trade; the poller
    # remains available because this connection also has alpaca:read.
    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    names = json_response_any(list) |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])
    assert "alpaca_check_approval_status" in names
    for trade_tool <- @alpaca_trade_tools, do: assert(trade_tool in names)

    # tools/call resolves the effect and STAGES it (no Alpaca creds are configured,
    # yet it succeeds — proof it routes through the approval gate, not inline execution)
    call =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{
          "name" => "alpaca_place_stock_order",
          "arguments" => %{"symbol" => "AAPL", "side" => "buy", "qty" => 1, "type" => "market"}
        })
      )

    [%{"type" => "text", "text" => text}] =
      get_in(json_response_any(call), ["result", "content"])

    payload = Jason.decode!(text)
    assert payload["status"] == "pending_approval"
    # request_id is the pending row's UUID — opaque to the agent, used to poll
    assert is_binary(payload["request_id"]) and payload["request_id"] != ""
    assert payload["poll_with"] == "alpaca_check_approval_status"

    # a content-bound pending row was actually persisted through the gate
    pending = Mcp.Approvals.list_pending()

    assert Enum.any?(pending, fn p ->
             p.id == payload["request_id"] and p.tool == "alpaca.place_stock_order" and
               p.sensitive and is_binary(p.sha_short)
           end)
  end

  test "with a delegated policy the SAME call auto-executes instead of staging" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["alpaca:read", "alpaca:trade"])

    # the owner has delegated bounded auto-execution of this tool to this connection
    {:ok, _policy} =
      Mcp.Approvals.Policy.create(%{
        "connection_id" => client_id,
        "tool" => "alpaca.place_stock_order",
        "constraints" => %{"daily_count_cap" => 100},
        "expires_at" => Mcp.Approvals.Policy.now() + 30 * 86_400,
        "created_by" => "webauthn:test"
      })

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    call =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{
          "name" => "alpaca_place_stock_order",
          "arguments" => %{"symbol" => "AAPL", "side" => "buy", "notional" => 100}
        })
      )

    body = inspect(json_response_any(call))
    # The policy short-circuits staging → the auto path runs. No Alpaca creds in the
    # test env, so it fails closed there — which is itself proof it auto-executed
    # rather than staging (a staged action never touches the executor).
    refute body =~ "pending_approval"
    assert body =~ "Auto-execution failed"

    # and nothing was left pending
    assert Mcp.Approvals.list_pending() == []
  end

  test "logbook context over MCP: scoped tools, write + FTS search" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["logbook:read", "logbook:write"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    # only logbook tools visible (time/whoami need other scopes)
    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))

    names =
      json_response_any(list)
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])
      |> Enum.sort()

    assert names == [
             "logbook_get",
             "logbook_link",
             "logbook_read",
             "logbook_search",
             "logbook_upkeep",
             "logbook_upkeep_report",
             "logbook_write"
           ]

    # write
    w =
      mcp_post(
        access,
        session_id,
        mcp_request(3, "tools/call", %{
          "name" => "logbook_write",
          "arguments" => %{"agent" => "t", "content" => "hello world from mcp"}
        })
      )

    assert json_response_any(w) |> get_in(["result"]) != nil

    # search finds it (prefix "wor" -> "wor*")
    s =
      mcp_post(
        access,
        session_id,
        mcp_request(4, "tools/call", %{
          "name" => "logbook_search",
          "arguments" => %{"agent" => "t", "query" => "wor"}
        })
      )

    assert inspect(json_response_any(s)) =~ "hello world from mcp"

    # A list of link objects passes schema validation on the real transport and
    # the earlier entry comes back flagged.
    %{rows: [[earlier_id]]} = Mcp.Repos.Logbook.query!("SELECT id FROM log_entries")

    c =
      mcp_post(
        access,
        session_id,
        mcp_request(5, "tools/call", %{
          "name" => "logbook_write",
          "arguments" => %{
            "agent" => "t",
            "content" => "hello planet instead",
            "corrects" => [%{"entry_id" => earlier_id, "quote" => "world"}],
            "resolves" => [earlier_id]
          }
        })
      )

    written = inspect(json_response_any(c))
    assert written =~ "corrects"
    assert written =~ "resolves"
    refute written =~ "rejected_links"

    r =
      mcp_post(
        access,
        session_id,
        mcp_request(6, "tools/call", %{
          "name" => "logbook_read",
          "arguments" => %{"agent" => "t", "limit" => 5}
        })
      )

    read = inspect(json_response_any(r))
    assert read =~ "corrected_by"
    assert read =~ "resolved_by"
    assert read =~ "partial"

    entry_count = fn ->
      %{rows: [[n]]} = Mcp.Repos.Logbook.query!("SELECT COUNT(*) FROM log_entries")
      n
    end

    # A digit-string id passes the schema and is linked. An id beyond the
    # 64-bit range costs only that link: the entry is still written.
    before = entry_count.()

    lenient =
      mcp_post(
        access,
        session_id,
        mcp_request(7, "tools/call", %{
          "name" => "logbook_write",
          "arguments" => %{
            "agent" => "t",
            "content" => "second answer",
            "resolves" => [Integer.to_string(earlier_id), 99_999_999_999_999_999_999]
          }
        })
      )

    lenient_result = json_response_any(lenient)
    assert get_in(lenient_result, ["result", "isError"]) == false
    assert inspect(lenient_result) =~ "resolves"
    assert inspect(lenient_result) =~ "invalid_link"
    assert entry_count.() == before + 1

    # Arguments of the wrong type are refused before the tool runs: an explicit
    # error to the client, and nothing is written.
    refused =
      mcp_post(
        access,
        session_id,
        mcp_request(8, "tools/call", %{
          "name" => "logbook_write",
          "arguments" => %{
            "agent" => "t",
            "content" => "never stored",
            "corrects" => [earlier_id]
          }
        })
      )

    assert %{"error" => %{"code" => -32_602}} = json_response_any(refused)
    assert entry_count.() == before + 1
  end

  test "the bounded Health evidence reads are advertised and callable over the real transport" do
    client_id = register_client()
    %{access: access} = pair(client_id, ["health:read"])

    init = mcp_post(access, nil, mcp_request(1, "initialize", initialize_params()))
    [session_id] = get_resp_header(init, "mcp-session-id")

    _ =
      mcp_post(access, session_id, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    list = mcp_post(access, session_id, mcp_request(2, "tools/list", %{}))
    tools = json_response_any(list) |> get_in(["result", "tools"])
    names = Enum.map(tools, & &1["name"])

    bounded_reads = ~w(
      health_get_intake_status health_get_observations
      health_list_quantity_series health_get_quantity_series_points
      health_get_sleep_sessions
    )

    for tool <- bounded_reads do
      assert tool in names, "expected #{tool} to be advertised under health:read"
      assert get_in(Enum.find(tools, &(&1["name"] == tool)), ["annotations", "readOnlyHint"])
    end

    calls = [
      {"health_get_intake_status", %{}, "status_version"},
      {"health_get_observations",
       %{"metric_id" => "hrv.sdnn", "from" => "2026-08-01", "to" => "2026-08-01"},
       "revision_scope"},
      {"health_list_quantity_series", %{"from" => "2026-08-01", "to" => "2026-08-01"},
       "unbound_summary"},
      {"health_get_sleep_sessions", %{"from" => "2026-08-01", "to" => "2026-08-01"},
       "derived_apple_sleep_samples"}
    ]

    for {{tool, arguments, marker}, index} <- Enum.with_index(calls, 3) do
      response =
        mcp_post(
          access,
          session_id,
          mcp_request(index, "tools/call", %{"name" => tool, "arguments" => arguments})
        )

      body = inspect(json_response_any(response))
      assert body =~ marker, "expected #{tool} to answer with #{marker}"
      refute body =~ "envelope_json"
    end

    # A bad cursor fails closed rather than restarting the traversal silently.
    bad_cursor =
      mcp_post(
        access,
        session_id,
        mcp_request(20, "tools/call", %{
          "name" => "health_get_observations",
          "arguments" => %{
            "metric_id" => "hrv.sdnn",
            "from" => "2026-08-01",
            "to" => "2026-08-01",
            "cursor" => "not-a-cursor"
          }
        })
      )

    assert inspect(json_response_any(bad_cursor)) =~ "invalid_cursor"
  end

  # ── helpers ──────────────────────────────────────────────────────────────────

  defp register_client do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post("/oauth/register", %{
      "client_name" => "umbrella-test",
      "redirect_uris" => [@redirect_uri],
      "grant_types" => ["authorization_code", "refresh_token"],
      "token_endpoint_auth_method" => "none"
    })
    |> json_response(201)
    |> Map.fetch!("client_id")
  end

  # Runs PKCE authorize + owner consent (granting `granted_scopes`) + token
  # exchange. Tests that need already-authorized sensitive scopes widen the
  # connection explicitly; initial passkey-sensitive grants are covered in the
  # authorization handoff tests.
  defp pair(client_id, granted_scopes) do
    base = Mcp.Auth.Config.issuer()
    verifier = :crypto.strong_rand_bytes(40) |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    params = %{
      "response_type" => "code",
      "client_id" => client_id,
      "redirect_uri" => @redirect_uri,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => "st",
      "resource" => base <> "/mcp"
    }

    consent =
      params
      |> stage_authorization_request()
      |> console_password_authorize(%{
        "password" => @owner_password,
        "grant_scopes" => granted_scopes
      })

    location = oauth_callback_from_continue_page(consent)

    code =
      location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("code")

    tokens =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "redirect_uri" => @redirect_uri,
        "client_id" => client_id,
        "code_verifier" => verifier,
        "resource" => base <> "/mcp"
      })
      |> json_response(200)

    if Enum.any?(granted_scopes, &Mcp.Auth.Config.sensitive_scope?/1) do
      {:ok, _} = Mcp.Console.set_connection_scopes(client_id, granted_scopes)
    end

    %{access: tokens["access_token"], refresh: tokens["refresh_token"]}
  end

  defp mcp_post(access_token, session_id, body, request_headers \\ []) do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{access_token}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn =
      Enum.reduce(request_headers, conn, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)

    conn = if session_id, do: put_req_header(conn, "mcp-session-id", session_id), else: conn
    post(conn, "/mcp", body)
  end

  defp mcp_request(id, method, params),
    do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

  defp initialize_params do
    %{
      "protocolVersion" => "2025-06-18",
      "capabilities" => %{},
      "clientInfo" => %{"name" => "umbrella-test", "version" => "0"}
    }
  end

  defp json_response_any(conn) do
    body = conn.resp_body
    content_type = conn |> get_resp_header("content-type") |> List.first() || ""

    cond do
      String.contains?(content_type, "application/json") ->
        Jason.decode!(body)

      String.contains?(content_type, "text/event-stream") ->
        body
        |> String.split("\n", trim: true)
        |> Enum.find_value(fn
          "data: " <> data -> Jason.decode!(data)
          _ -> nil
        end)

      true ->
        Jason.decode!(body)
    end
  end

  defp stage_authorization_request(params) do
    conn = get(build_conn(), "/oauth/authorize", params)
    "https://console.test/oauth/authorize/" <> id = redirected_to(conn, 302)
    id
  end

  defp console_authorize_page(id) do
    build_conn()
    |> dispatch(@console_endpoint, :get, "/oauth/authorize/#{id}")
    |> html_response(200)
  end

  defp console_password_authorize(id, params) do
    build_conn()
    |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
    |> dispatch(@console_endpoint, :post, "/oauth/authorize/#{id}/password", params)
  end

  defp assert_scope_enabled(html, scope) do
    assert html =~ ~s(value="#{scope}")
    refute html =~ ~r/value="#{Regex.escape(scope)}"[^>]*disabled/
  end

  defp assert_scope_disabled(html, scope) do
    assert html =~ ~r/value="#{Regex.escape(scope)}"[^>]*disabled/
  end
end
