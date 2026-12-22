defmodule McpWeb.Console.LiveTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    pid2 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    pid3 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Llm, shared: true)
    pid4 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Audit, shared: true)
    pid5 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)
    pid6 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Health, shared: true)
    pid7 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Parqet, shared: true)
    pid8 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Scalable, shared: true)
    pid9 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Music, shared: true)
    pid10 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Environment, shared: true)
    pid11 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.SyncDiagnostics, shared: true)
    pid12 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Food, shared: true)
    pid13 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Email, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid2)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid3)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid4)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid5)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid6)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid7)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid8)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid9)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid10)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid11)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid12)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid13)
      Application.delete_env(:mcp, :kagi_api_key)
      Application.delete_env(:mcp, :whoop_client_id)
      Application.delete_env(:mcp, :whoop_client_secret)
      Application.delete_env(:mcp, :whoop_adapter_enabled)
      Application.put_env(:mcp, :lastfm_adapter_enabled, false)
      Application.delete_env(:mcp, :lastfm_username)
      Application.delete_env(:mcp, :lastfm_api_key)
      Application.delete_env(:mcp_web, :data_sources_reload_debounce_ms)
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "home renders the operational overview without repeating scopes or contexts", %{conn: conn} do
    now = System.system_time(:second)

    Mcp.Repos.Audit.insert!(%Mcp.RequestLog.Entry{
      at: now,
      client_id: "client-overview",
      tool: "health.summary",
      status: "ok",
      duration_ms: 42
    })

    Mcp.Repos.Llm.insert!(%Mcp.Llm.Call{
      at: now,
      provider: "openrouter",
      model: "google/gemini-3.5-flash",
      context: "health",
      task: "summary",
      total_tokens: 1_250,
      cost_usd: 0.01,
      status: "ok"
    })

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, "#overview-stats", "SERVER")
    assert has_element?(view, "#overview-stats", "LOCAL_DATA")
    assert has_element?(view, "#overview-stats", "REQUESTS_24H")
    assert has_element?(view, "#overview-stats", "TOKENS_")
    assert has_element?(view, "#overview-server[aria-labelledby='overview-server-title']")
    assert has_element?(view, "#overview-storage[aria-labelledby='overview-storage-title']")
    assert has_element?(view, "#overview-storage-sqlite-databases", "SQLite databases")
    assert has_element?(view, "#overview-storage-sqlite-wal", "WAL file bytes")
    assert has_element?(view, "#overview-storage .tc-overview-store-name")
    assert has_element?(view, "#overview-storage .tc-overview-store-bytes")
    assert has_element?(view, "#overview-storage [data-storage-part='database']", "db")
    assert has_element?(view, "#overview-storage [data-storage-part='wal']", "wal file")
    assert has_element?(view, "#overview-requests[aria-labelledby='overview-requests-title']")
    assert has_element?(view, "#overview-llm[aria-labelledby='overview-llm-title']", "1,250")
    assert has_element?(view, "#overview-requests .tc-traffic-slot")
    assert has_element?(view, "h1.sr-only")
    assert has_element?(view, "button[aria-controls='tc-side']")
    refute has_element?(view, "main", "SUPPORTED_SCOPES")
    refute has_element?(view, "main", "ls contexts/")
  end

  test "connections renders the unified clients list", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/connections")
    assert html =~ "clients ls --all"
    assert html =~ "service tokens"
    # the create form is behind the toolbar button, not rendered at rest
    assert html =~ "+ service token"
    refute html =~ "new-service-token"
  end

  test "connections: create a service token (one-time reveal), then revoke it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/connections")

    # the form opens on demand from the toolbar
    html = view |> element("button[phx-click='new_token_form']") |> render_click()
    assert html =~ "new-service-token"
    # the scope picker groups by context: mono "ctx/" row label + suffix chips
    assert html =~ "food/"
    assert html =~ ">:write</span>"
    assert html =~ ~s(value="food:write")

    html =
      view
      |> form("#new-service-token", %{"name" => "lethe", "scopes" => ["food:write"]})
      |> render_submit()

    assert html =~ "created — copy it now"
    assert html =~ "mcpt_"
    assert html =~ "food:write"
    # the form closes again after a successful create
    refute html =~ "new-service-token"

    [st] = Mcp.Auth.ServiceTokens.list()
    assert st.name == "lethe" and st.scope == "food:write" and st.revoked == false

    html =
      view
      |> element("button[phx-value-id='#{st.id}'][phx-click='revoke_token']")
      |> render_click()

    assert html =~ "revoked"
    assert hd(Mcp.Auth.ServiceTokens.list()).revoked == true
  end

  test "connections: creating a token with a sensitive scope mints only the safe subset and stages the rest",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/connections")
    view |> element("button[phx-click='new_token_form']") |> render_click()

    html =
      view
      |> form("#new-service-token", %{
        "name" => "lethe",
        "scopes" => ["food:read", "email:send"]
      })
      |> render_submit()

    # the token exists with ONLY the non-sensitive subset
    assert html =~ "mcpt_"
    [st] = Mcp.Auth.ServiceTokens.list()
    assert st.scope == "food:read"

    # the sensitive addition is STAGED as the same action the edit path uses
    assert html =~ "scope-approval-dialog"
    assert html =~ "passkey approval required"

    staged =
      Enum.find(Mcp.Approvals.list_pending(), &(&1.tool == "console.set_service_token_scopes"))

    assert staged
    payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(staged.id))
    assert payload["token_id"] == "#{st.id}"
    assert Enum.sort(payload["scopes"]) == ["email:send", "food:read"]
    assert payload["added"] == ["email:send"]
  end

  test "connections: a token requesting only a sensitive financial scope is not minted", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/connections")
    view |> element("button[phx-click='new_token_form']") |> render_click()

    html =
      view
      |> form("#new-service-token", %{"name" => "lethe", "scopes" => ["scalable:read"]})
      |> render_submit()

    assert html =~ "at least one non-sensitive scope"
    assert Mcp.Auth.ServiceTokens.list() == []
    assert Mcp.Approvals.list_pending() == []
  end

  test "connections: edit a service token's scopes — direct apply + sensitive-add staging", %{
    conn: conn
  } do
    {:ok, %{id: id}} = Mcp.Auth.ServiceTokens.create("lethe", ["food:read"])
    {:ok, view, _html} = live(conn, "/connections")

    # non-sensitive widening applies immediately
    html =
      view
      |> form("#token-scopes-#{id}", %{"scopes" => ["food:read", "food:write"]})
      |> render_submit()

    assert html =~ "Token scopes updated"
    assert Mcp.Auth.ServiceTokens.list() |> hd() |> Map.get(:scope) == "food:read food:write"

    # adding a sensitive scope is STAGED, not applied (token unchanged until passkey)
    html =
      view
      |> form("#token-scopes-#{id}", %{"scopes" => ["food:read", "food:write", "email:send"]})
      |> render_submit()

    assert html =~ "scope-approval-dialog"
    assert html =~ "passkey approval required"
    assert Mcp.Auth.ServiceTokens.list() |> hd() |> Map.get(:scope) == "food:read food:write"

    render_hook(view, "set_token_scopes", %{
      "token_id" => "#{id}",
      "scopes" => ["food:read", "food:write", "email:send"]
    })

    assert 1 ==
             Enum.count(
               Mcp.Approvals.list_pending(),
               &(&1.tool == "console.set_service_token_scopes")
             )

    assert has_element?(view, "#scope-pending-token-#{id}")
  end

  test "connections: a stale service-token edit cannot restore a removed financial scope", %{
    conn: conn
  } do
    {:ok, %{id: id}} =
      Mcp.Auth.ServiceTokens.create("stale-finance", ["food:read", "scalable:read"])

    {:ok, view, _html} = live(conn, "/connections")

    # Another tab removes the grandfathered financial scope after this view has
    # loaded. The stale view still believes retaining it is not an addition.
    assert {:ok, "food:read"} = Mcp.Auth.ServiceTokens.set_scopes(id, ["food:read"])

    html =
      render_hook(view, "set_token_scopes", %{
        "token_id" => "#{id}",
        "scopes" => ["food:read", "scalable:read"]
      })

    assert html =~ "token scopes changed in another tab"
    assert hd(Mcp.Auth.ServiceTokens.list()).scope == "food:read"
    assert Mcp.Approvals.list_pending() == []

    # The drift response refreshes the view. Repeating the request now sees the
    # financial scope as an addition and stages it for passkey review.
    render_hook(view, "set_token_scopes", %{
      "token_id" => "#{id}",
      "scopes" => ["food:read", "scalable:read"]
    })

    assert hd(Mcp.Auth.ServiceTokens.list()).scope == "food:read"

    [row] =
      Enum.filter(
        Mcp.Approvals.list_pending(),
        &(&1.tool == "console.set_service_token_scopes")
      )

    payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
    assert payload["previous_scopes"] == ["food:read"]
    assert payload["added"] == ["scalable:read"]
  end

  test "removing a connection deletes its client + tokens", %{conn: conn} do
    now = System.system_time(:second)

    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-rm",
      client_name: "Removable",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: now
    })

    Mcp.Repos.Auth.insert!(%Mcp.Auth.Token{
      client_id: "client-rm",
      access_token_hash: "h1",
      refresh_token_hash: "r1",
      scope: "mcp:read",
      sub: "owner",
      family_id: "fam1",
      access_expires_at: now + 3600,
      refresh_expires_at: now + 7200
    })

    {:ok, view, html} = live(conn, "/connections")
    assert html =~ "client-rm"

    render_hook(view, "remove", %{"id" => "client-rm"})

    assert Mcp.Console.connection("client-rm") == nil
    assert Mcp.Repos.Auth.all(from(t in Mcp.Auth.Token, where: t.client_id == "client-rm")) == []
    refute render(view) =~ "client-rm"
  end

  test "selecting a subset stages a passkey removal of only those (nothing deleted yet)", %{
    conn: conn
  } do
    now = System.system_time(:second)

    for id <- ~w(keep drop1 drop2) do
      Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
        client_id: id,
        client_name: id,
        redirect_uris: "x",
        client_id_issued_at: now
      })
    end

    {:ok, view, _html} = live(conn, "/connections")
    render_hook(view, "toggle_select", %{"id" => "oauth:drop1"})
    render_hook(view, "toggle_select", %{"id" => "oauth:drop2"})
    html = render_hook(view, "remove_selected", %{})

    # staged for the passkey ceremony — NOTHING is deleted yet
    assert html =~ "staged"
    assert Enum.sort(Enum.map(Mcp.Console.connections(), & &1.client_id)) == ~w(drop1 drop2 keep)
    # the selection is cleared once staged
    assert html =~ "0 of 3 selected"

    staged = Enum.find(Mcp.Approvals.list_pending(), &(&1.tool == "console.remove_clients"))
    assert staged
    payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(staged.id))
    assert Enum.sort(payload["oauth_client_ids"]) == ["drop1", "drop2"]
    assert payload["service_token_ids"] == []

    # driving the executor with the staged payload performs exactly that removal
    assert {:ok, %{"clients_removed" => 2}} =
             Mcp.Approvals.Executor.run("console.remove_clients", payload)

    assert Enum.map(Mcp.Console.connections(), & &1.client_id) == ["keep"]
  end

  test "unified list: a mixed selection stages ONE removal covering oauth AND service tokens",
       %{conn: conn} do
    now = System.system_time(:second)

    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "c1",
      client_name: "C1",
      redirect_uris: "x",
      client_id_issued_at: now
    })

    {:ok, %{id: tid}} = Mcp.Auth.ServiceTokens.create("lethe", ["food:read"])

    {:ok, view, html} = live(conn, "/connections")
    # both kinds render as one list with kind badges
    assert html =~ "[oauth]"
    assert html =~ "[token]"

    render_hook(view, "toggle_select", %{"id" => "oauth:c1"})
    render_hook(view, "toggle_select", %{"id" => "token:#{tid}"})
    html = render_hook(view, "remove_selected", %{})

    # staged, not executed: both kinds are still there
    assert html =~ "staged"
    assert length(Mcp.Console.connections()) == 1
    assert length(Mcp.Auth.ServiceTokens.list()) == 1

    staged = Enum.find(Mcp.Approvals.list_pending(), &(&1.tool == "console.remove_clients"))
    payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(staged.id))
    # the effect is content-bound: resolved ids AND human-readable names
    assert payload["oauth_client_ids"] == ["c1"]
    assert payload["oauth_client_names"] == ["C1"]
    assert payload["service_token_ids"] == [tid]
    assert payload["service_token_names"] == ["lethe"]

    # the approval card renders the staged removal meaningfully
    {:ok, _view, approvals_html} = live(conn, "/approvals")
    assert approvals_html =~ "console.remove_clients"
    assert approvals_html =~ "C1"
    assert approvals_html =~ "lethe"

    assert {:ok, summary} = Mcp.Approvals.Executor.run("console.remove_clients", payload)

    assert summary == %{
             "clients_removed" => 1,
             "oauth_tokens_revoked" => 0,
             "service_tokens_deleted" => 1
           }

    assert Mcp.Console.connections() == []
    assert Mcp.Auth.ServiceTokens.list() == []
  end

  test "remove all stages a passkey removal of everything currently listed", %{conn: conn} do
    now = System.system_time(:second)

    for i <- 1..2 do
      Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
        client_id: "client-#{i}",
        client_name: "C#{i}",
        redirect_uris: "x",
        client_id_issued_at: now
      })
    end

    {:ok, %{id: tid}} = Mcp.Auth.ServiceTokens.create("lethe", ["food:read"])

    {:ok, view, _html} = live(conn, "/connections")
    html = render_hook(view, "remove_all", %{})

    # staged, not executed
    assert html =~ "staged"
    assert length(Mcp.Console.connections()) == 2
    assert length(Mcp.Auth.ServiceTokens.list()) == 1

    staged = Enum.find(Mcp.Approvals.list_pending(), &(&1.tool == "console.remove_clients"))
    payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(staged.id))
    assert Enum.sort(payload["oauth_client_ids"]) == ["client-1", "client-2"]
    assert payload["service_token_ids"] == [tid]

    assert {:ok, summary} = Mcp.Approvals.Executor.run("console.remove_clients", payload)
    assert summary["clients_removed"] == 2
    assert summary["service_tokens_deleted"] == 1
    assert Mcp.Console.connections() == []
    assert Mcp.Auth.ServiceTokens.list() == []
  end

  test "tools lists the registry with scopes", %{conn: conn} do
    {:ok, view, html} = live(conn, "/tools")
    refute has_element?(view, ".tc-legend")

    # contexts render as collapsed groups by default
    assert html =~ "mcp/"
    assert html =~ "parqet/"
    # searching surfaces matching tools (and their scopes)
    html = render_change(element(view, "form[phx-change=search]"), %{q: "whoami"})
    assert html =~ "whoami"
    assert html =~ "mcp:read"
    # the description panel is hidden until the tool row is clicked, then revealed
    refute has_element?(view, "#mcp-tools-registry .tc-tool-desc")
    html = view |> element(~s|button[phx-value-name="mcp.whoami"]|) |> render_click()
    assert has_element?(view, "#mcp-tools-registry .tc-tool-desc")
    assert html =~ "Reports the current connection"
  end

  test "router owns the complete unique HTTP intake catalog" do
    intakes = McpWeb.Router.http_intakes()

    intake_pipelines = [
      :upload_image,
      :upload_document,
      :location_ingest,
      :apple_health_ingest,
      :apple_health_scan_status,
      :beeper_chat_ingest,
      :beeper_chat_preflight,
      :beeper_chat_writer_lease
    ]

    pipeline_routes =
      McpWeb.Router
      |> Phoenix.Router.routes()
      |> Enum.reject(&(&1.verb == :*))
      |> Enum.filter(fn route ->
        method = route.verb |> Atom.to_string() |> String.upcase()
        info = Phoenix.Router.route_info(McpWeb.Router, method, route.path, "")
        Enum.any?(intake_pipelines, &(&1 in info.pipe_through))
      end)
      |> MapSet.new(&{&1.verb |> Atom.to_string() |> String.upcase(), &1.path})

    assert length(intakes) == 9
    assert MapSet.size(MapSet.new(intakes, & &1.id)) == 9
    assert MapSet.new(intakes, &{&1.method, &1.path}) == pipeline_routes

    assert MapSet.new(intakes, &{&1.method, &1.path}) ==
             MapSet.new([
               {"POST", "/food-photo"},
               {"POST", "/upload-document"},
               {"POST", "/location"},
               {"POST", "/health/apple/batches"},
               {"PUT", "/health/apple/series/chunks"},
               {"POST", "/health/apple/scan-status"},
               {"POST", "/crm/chat-activity/batches"},
               {"POST", "/crm/chat-activity/preflight"},
               {"POST", "/crm/chat-activity/writer-lease"}
             ])

    assert Enum.all?(intakes, fn intake ->
             intake.auth != "" and intake.access != "" and intake.description != ""
           end)
  end

  test "tools separates designated HTTP intake routes from the MCP registry", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tools")

    assert has_element?(view, "#http-intake-endpoints")
    assert has_element?(view, "#mcp-tools-registry + #http-intake-endpoints")

    assert has_element?(
             view,
             ~s|#http-intake-jump[href="#http-intake-toggle"][aria-label="Jump to 9 separate HTTP intake endpoints"]|
           )

    assert has_element?(view, ~s|button#http-intake-toggle[type="button"][aria-expanded="false"]|)

    assert has_element?(
             view,
             ~s|button#http-intake-toggle[aria-label="HTTP intake endpoints, 9 separate from MCP"]|
           )

    assert has_element?(view, "#http-intake-toggle > .flex.basis-full.shrink-0")
    assert has_element?(view, "#http-intake-toggle > .faint.basis-full.shrink-0")
    assert has_element?(view, "#http-intake-list[hidden]")
    assert has_element?(view, "#http-intake-jump", "9 separate HTTP intake endpoints")

    view |> element("#http-intake-toggle") |> render_click()

    assert has_element?(view, ~s|#http-intake-toggle[aria-expanded="true"]|)
    assert has_element?(view, "#http-intake-list[role=list]")
    refute has_element?(view, "#http-intake-list[hidden]")
    assert has_element?(view, "#http-intake-food-photo", "POST")
    assert has_element?(view, "#http-intake-food-photo", "/food-photo")
    assert has_element?(view, "#http-intake-upload-document", "/upload-document")
    assert has_element?(view, "#http-intake-location", "/location")
    assert has_element?(view, "#http-intake-apple-health-batches", "POST")

    assert has_element?(
             view,
             ~s|#http-intake-apple-health-batches-toggle[aria-expanded="false"]|
           )

    render_hook(view, "toggle_http_intake", %{"id" => "unknown-intake"})
    render_hook(view, "toggle_http_intake", %{})

    assert has_element?(
             view,
             ~s|#http-intake-apple-health-batches-toggle[aria-expanded="false"]|
           )

    assert has_element?(
             view,
             "#http-intake-apple-health-batches",
             "/health/apple/batches"
           )

    assert has_element?(
             view,
             "#http-intake-apple-health-batches-toggle",
             "Apple Health bearer token"
           )

    assert has_element?(view, "#http-intake-apple-health-batches-description[hidden]")

    view |> element("#http-intake-apple-health-batches-toggle") |> render_click()

    assert has_element?(
             view,
             ~s|#http-intake-apple-health-batches-toggle[aria-expanded="true"]|
           )

    refute has_element?(view, "#http-intake-apple-health-batches-description[hidden]")

    assert has_element?(
             view,
             "#http-intake-apple-health-batches-description",
             "X-Apple-Health-Installation-ID"
           )

    assert has_element?(
             view,
             "#http-intake-apple-health-batches-description",
             "not as a credential"
           )

    assert has_element?(view, "#http-intake-apple-health-series-chunks", "PUT")

    assert has_element?(
             view,
             "#http-intake-apple-health-series-chunks",
             "/health/apple/series/chunks"
           )

    assert has_element?(view, "#http-intake-apple-health-scan-status", "POST")

    assert has_element?(
             view,
             "#http-intake-apple-health-scan-status",
             "/health/apple/scan-status"
           )

    assert has_element?(
             view,
             "#http-intake-apple-health-scan-status",
             "Apple Health bearer token"
           )

    assert has_element?(view, "#http-intake-apple-health-scan-status-description[hidden]")

    view |> element("#http-intake-apple-health-scan-status-toggle") |> render_click()

    refute has_element?(view, "#http-intake-apple-health-scan-status-description[hidden]")

    assert has_element?(
             view,
             "#http-intake-apple-health-scan-status-description",
             "explicitly unverified scan-progress claim without health values"
           )

    assert has_element?(
             view,
             "#http-intake-apple-health-scan-status-description",
             "X-Apple-Health-Installation-ID"
           )

    assert has_element?(view, "#http-intake-beeper-chat-activity", "POST")

    assert has_element?(
             view,
             "#http-intake-beeper-chat-activity",
             "/crm/chat-activity/batches"
           )

    assert has_element?(view, "#http-intake-beeper-chat-activity", "Beeper bridge bearer token")
    assert has_element?(view, "#http-intake-beeper-chat-activity-description[hidden]")

    view |> element("#http-intake-beeper-chat-activity-toggle") |> render_click()

    refute has_element?(view, "#http-intake-beeper-chat-activity-description[hidden]")

    assert has_element?(
             view,
             "#http-intake-beeper-chat-activity-description",
             "no message-content field"
           )

    assert has_element?(
             view,
             "#http-intake-beeper-chat-activity-description",
             "X-Beeper-Installation-ID"
           )

    assert has_element?(
             view,
             "#http-intake-beeper-chat-activity-description",
             "not as a credential"
           )

    assert has_element?(view, "#http-intake-beeper-chat-preflight", "POST")

    assert has_element?(
             view,
             "#http-intake-beeper-chat-preflight",
             "/crm/chat-activity/preflight"
           )

    assert has_element?(view, "#http-intake-beeper-chat-preflight-toggle", "non-mutating")
    assert has_element?(view, "#http-intake-beeper-chat-preflight-description[hidden]")

    view |> element("#http-intake-beeper-chat-preflight-toggle") |> render_click()

    refute has_element?(view, "#http-intake-beeper-chat-preflight-description[hidden]")

    assert has_element?(
             view,
             "#http-intake-beeper-chat-preflight-description",
             "expected account-lane sequence"
           )

    assert has_element?(
             view,
             "#http-intake-beeper-chat-preflight-description",
             "X-Beeper-Installation-ID"
           )

    assert has_element?(view, "#http-intake-beeper-chat-writer-lease", "POST")

    assert has_element?(
             view,
             "#http-intake-beeper-chat-writer-lease",
             "/crm/chat-activity/writer-lease"
           )

    assert has_element?(
             view,
             "#http-intake-beeper-chat-writer-lease-toggle[aria-expanded='false']",
             "coordinating write"
           )

    assert has_element?(view, "#http-intake-beeper-chat-writer-lease-description[hidden]")

    view |> element("#http-intake-beeper-chat-writer-lease-toggle") |> render_click()

    refute has_element?(view, "#http-intake-beeper-chat-writer-lease-description[hidden]")

    assert has_element?(
             view,
             "#http-intake-beeper-chat-writer-lease-description",
             "Acquire, renew, or release the destination-wide fenced writer lease"
           )

    assert has_element?(
             view,
             "#http-intake-beeper-chat-writer-lease-description",
             "Requires X-Beeper-Installation-ID"
           )

    assert has_element?(
             view,
             "#http-intake-beeper-chat-writer-lease-description",
             "never returns a raw installation or writer grant"
           )

    assert has_element?(view, "#http-intake-toggle", "separate from MCP")
    assert has_element?(view, "#http-intake-toggle", "excluded from MCP")
    assert has_element?(view, "#http-intake-food-photo-toggle", "write-only")
    assert has_element?(view, "#http-intake-food-photo-toggle", "non-MCP")
    assert has_element?(view, "#mcp-tools-registry")

    filtered = render_change(element(view, "form[phx-change=search]"), %{q: "whoami"})
    assert filtered =~ "/food-photo"
    assert filtered =~ "/health/apple/batches"
    assert has_element?(view, ~s|#http-intake-toggle[aria-expanded="true"]|)

    view |> element("#http-intake-toggle") |> render_click()
    assert has_element?(view, ~s|#http-intake-toggle[aria-expanded="false"]|)
    assert has_element?(view, "#http-intake-list[hidden]")

    count_status = view |> element("#mcp-tools-count") |> render()
    assert count_status =~ "/#{Mcp.Registry.count()} MCP tools match"
  end

  test "unauthenticated socket is redirected to /login" do
    conn = build_conn() |> Plug.Test.init_test_session(%{})
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")
  end

  test "security page lists passkeys + offers enrollment", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/security")
    assert html =~ "enrolled_passkeys"
    assert html =~ "+ add passkey"
    assert html =~ "console.test"
  end

  test "starting enrollment pushes a webauthn-create event with creation options", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/security")

    view
    |> form("#passkey-enroll form", %{label: "Test key"})
    |> render_submit()

    assert_push_event(view, "webauthn-create", %{rp: %{id: "console.test"}, challenge: ch})
    assert is_binary(ch)
  end

  test "with a passkey enrolled, another enrollment demands a step-up (not a direct create)",
       %{conn: conn} do
    enroll_passkey()
    {:ok, view, _html} = live(conn, "/security")

    render_hook(view, "register_begin", %{"label" => "second key", "attachment" => ""})

    # A get() (prove an existing key) is requested — NOT a create() — before the
    # server will enroll another authenticator.
    assert_push_event(view, "webauthn-stepup", %{challenge: ch})
    assert is_binary(ch)
  end

  test "with a passkey enrolled, removing one demands step-up and does not delete without it",
       %{conn: conn} do
    %{cred: cred} = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/security")

    render_hook(view, "remove", %{"id" => to_string(cred.id)})

    assert_push_event(view, "webauthn-stepup", %{})
    # A Console session alone cannot remove a passkey — it's still there.
    assert Mcp.Webauthn.get(cred.id)
  end

  test "a valid step-up assertion completes the pending removal", %{conn: conn} do
    %{cred: cred, raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/security")

    render_hook(view, "remove", %{"id" => to_string(cred.id)})
    assert_push_event(view, "webauthn-stepup", %{challenge: ch})

    challenge = Mcp.Webauthn.authentication_challenge(Base.url_decode64!(ch, padding: false))
    render_hook(view, "stepup_verify", signed_assertion(challenge, raw_id, priv, 2))

    refute Mcp.Webauthn.get(cred.id)
  end

  test "an invalid step-up assertion is refused and the credential remains", %{conn: conn} do
    %{cred: cred, raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/security")

    render_hook(view, "remove", %{"id" => to_string(cred.id)})
    assert_push_event(view, "webauthn-stepup", %{challenge: ch})

    challenge = Mcp.Webauthn.authentication_challenge(Base.url_decode64!(ch, padding: false))
    good = signed_assertion(challenge, raw_id, priv, 2)

    bad = %{
      good
      | "signature" => Base.url_encode64(:crypto.strong_rand_bytes(70), padding: false)
    }

    render_hook(view, "stepup_verify", bad)

    assert Mcp.Webauthn.get(cred.id)
  end

  # WebAuthn test helpers (mirror Mcp.WebauthnAssertionTest): a real P-256 keypair,
  # a stored credential, and a genuinely-signed assertion with string keys (the
  # shape the JS hook pushes back).
  defp enroll_passkey, do: enroll_passkey_kp(sign_count: 1).cred

  defp enroll_passkey_kp(opts) do
    sign_count = Keyword.get(opts, :sign_count, 1)
    {pub, priv} = :crypto.generate_key(:ecdh, :prime256v1)
    <<0x04, x::binary-size(32), y::binary-size(32)>> = pub
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}
    raw_id = :crypto.strong_rand_bytes(16)
    cid = Base.url_encode64(raw_id, padding: false)

    {:ok, cred} =
      %Mcp.Auth.WebauthnCredential{}
      |> Ecto.Changeset.change(%{
        credential_id: cid,
        public_key: :erlang.term_to_binary(cose),
        aaguid: "00000000",
        sign_count: sign_count,
        created_at: System.system_time(:second)
      })
      |> Mcp.Repos.Auth.insert()

    %{cred: cred, raw_id: raw_id, priv: priv, cid: cid}
  end

  defp signed_assertion(challenge, raw_id, priv, sign_count) do
    client_data =
      Jason.encode!(%{
        type: "webauthn.get",
        challenge: Base.url_encode64(challenge.bytes, padding: false),
        origin: challenge.origin
      })

    auth_data =
      :crypto.hash(:sha256, challenge.rp_id) <>
        <<0x05>> <> <<sign_count::unsigned-big-integer-size(32)>>

    sig =
      :crypto.sign(:ecdsa, :sha256, auth_data <> :crypto.hash(:sha256, client_data), [
        priv,
        :prime256v1
      ])

    %{
      "credential_id" => Base.url_encode64(raw_id, padding: false),
      "authenticator_data" => Base.url_encode64(auth_data, padding: false),
      "signature" => Base.url_encode64(sig, padding: false),
      "client_data_json" => Base.url_encode64(client_data, padding: false)
    }
  end

  test "approval inbox renders empty + shows a staged action with its echo-back", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/approvals")
    assert html =~ "approvals --inbox"
    assert html =~ "no actions awaiting approval"

    {:ok, row} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/42.ics", "summary" => "Dentist"})

    {:ok, _view, html} = live(conn, "/approvals")
    assert html =~ "cal.delete_event"
    assert html =~ "Dentist"
    assert html =~ "approve · passkey"
    assert html =~ ~s(href="/approvals/#{row.id}")
  end

  test "Approvals grants diagnostic access once per OAuth connection and removes it directly", %{
    conn: conn
  } do
    now = System.system_time(:second)

    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "diagnostic-oauth",
      client_name: "Debug Agent",
      redirect_uris: "https://example.com/callback",
      client_id_issued_at: now
    })

    Mcp.Repos.Auth.insert!(%Mcp.Auth.Token{
      client_id: "diagnostic-oauth",
      access_token_hash: "diagnostic-access-hash",
      refresh_token_hash: "diagnostic-refresh-hash",
      scope: "mcp:read",
      sub: "owner",
      family_id: "diagnostic-family",
      access_expires_at: now + 3_600,
      refresh_expires_at: now + 7_200
    })

    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/approvals")

    row_selector = "#diagnostic-access-oauth-diagnostic-oauth"
    assert has_element?(view, row_selector, "Debug Agent")
    assert has_element?(view, row_selector, "not allowed")

    view
    |> element("#diagnostic-allow-oauth-diagnostic-oauth")
    |> render_click()

    [row] =
      Enum.filter(
        Mcp.Approvals.list_pending(),
        &(&1.tool == "console.set_connection_scopes")
      )

    payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
    assert payload["connection_id"] == "diagnostic-oauth"
    assert payload["previous_scopes"] == ["mcp:read"]
    assert payload["added"] == ["diagnostics:read"]
    assert payload["scopes"] == ["diagnostics:read", "mcp:read"]
    assert Mcp.Console.connection("diagnostic-oauth").scopes == ["mcp:read"]
    assert has_element?(view, row_selector, "approval pending")

    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    assert request_id == row.id

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    assertion = signed_assertion(challenge, raw_id, priv, 2)

    render_hook(
      view,
      "approve_complete",
      Map.merge(assertion, %{
        "request_id" => row.id,
        "ceremony_nonce" => ceremony_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "executed"

    assert Mcp.Console.connection("diagnostic-oauth").scopes == [
             "diagnostics:read",
             "mcp:read"
           ]

    assert has_element?(view, row_selector, "always allowed")
    assert has_element?(view, "#diagnostic-deny-oauth-diagnostic-oauth")

    view
    |> element("#diagnostic-deny-oauth-diagnostic-oauth")
    |> render_click()

    assert Mcp.Console.connection("diagnostic-oauth").scopes == ["mcp:read"]
    assert has_element?(view, row_selector, "not allowed")
    assert Mcp.Approvals.list_pending() == []
    assert Mcp.Repos.Approvals.aggregate(Mcp.Approvals.AutoPolicy, :count, :id) == 0
  end

  test "Approvals manages diagnostic access for named service tokens from the same scope grant",
       %{conn: conn} do
    {:ok, %{id: id}} = Mcp.Auth.ServiceTokens.create("Diagnostics Bot", ["mcp:read"])
    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/approvals")
    row_selector = "#diagnostic-access-token-#{id}"

    assert has_element?(view, row_selector, "service token")
    assert has_element?(view, row_selector, "not allowed")

    view
    |> element("#diagnostic-allow-token-#{id}")
    |> render_click()

    [row] =
      Enum.filter(
        Mcp.Approvals.list_pending(),
        &(&1.tool == "console.set_service_token_scopes")
      )

    payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
    assert payload["token_id"] == to_string(id)
    assert payload["added"] == ["diagnostics:read"]
    assert hd(Mcp.Auth.ServiceTokens.list()).scope == "mcp:read"
    assert has_element?(view, row_selector, "approval pending")

    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    assert request_id == row.id

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    assertion = signed_assertion(challenge, raw_id, priv, 2)

    render_hook(
      view,
      "approve_complete",
      Map.merge(assertion, %{
        "request_id" => row.id,
        "ceremony_nonce" => ceremony_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert hd(Mcp.Auth.ServiceTokens.list()).scope == "diagnostics:read mcp:read"
    assert has_element?(view, row_selector, "always allowed")

    view
    |> element("#diagnostic-deny-token-#{id}")
    |> render_click()

    assert hd(Mcp.Auth.ServiceTokens.list()).scope == "mcp:read"
    assert has_element?(view, row_selector, "not allowed")
    assert Mcp.Approvals.list_pending() == []
  end

  test "Approvals revokes a diagnostics-only token and labels inactive credentials truthfully",
       %{conn: conn} do
    {:ok, %{id: id, token: plaintext}} =
      Mcp.Auth.ServiceTokens.create("Dedicated Diagnostics Bot", ["diagnostics:read"])

    {:ok, view, _html} = live(conn, "/approvals")
    row_selector = "#diagnostic-access-token-#{id}"

    assert has_element?(view, row_selector, "always allowed")
    assert has_element?(view, "#diagnostic-deny-token-#{id}", "revoke token")

    view
    |> element("#diagnostic-deny-token-#{id}")
    |> render_click()

    token = Enum.find(Mcp.Auth.ServiceTokens.list(), &(&1.id == id))
    assert token.revoked
    assert :error = Mcp.Auth.ServiceTokens.verify(plaintext)
    assert has_element?(view, row_selector, "inactive")
    refute has_element?(view, row_selector, "always allowed")
    assert Mcp.Approvals.list_pending() == []
  end

  test "Approvals grants refreshable OAuth credentials but not fully expired ones", %{conn: conn} do
    now = System.system_time(:second)

    for {client_id, name, refresh_expires_at} <- [
          {"refreshable-diagnostics", "Refreshable Agent", now + 3_600},
          {"expired-diagnostics", "Expired Agent", now - 1}
        ] do
      Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
        client_id: client_id,
        client_name: name,
        redirect_uris: "https://example.com/callback",
        client_id_issued_at: now
      })

      Mcp.Repos.Auth.insert!(%Mcp.Auth.Token{
        client_id: client_id,
        access_token_hash: "#{client_id}-access",
        refresh_token_hash: "#{client_id}-refresh",
        scope: "mcp:read",
        sub: "owner",
        family_id: "#{client_id}-family",
        access_expires_at: now - 1,
        refresh_expires_at: refresh_expires_at
      })
    end

    {:ok, view, _html} = live(conn, "/approvals")

    assert has_element?(
             view,
             "#diagnostic-allow-oauth-refreshable-diagnostics",
             "always allow"
           )

    assert has_element?(view, "#diagnostic-access-oauth-expired-diagnostics", "inactive")
    refute has_element?(view, "#diagnostic-allow-oauth-expired-diagnostics")
  end

  test "approval detail deep link renders only the requested staged action", %{conn: conn} do
    {:ok, requested} =
      Mcp.Approvals.stage("cal.delete_event", %{
        "href" => "/cal/requested.ics",
        "summary" => "Requested event"
      })

    {:ok, other} =
      Mcp.Approvals.stage("cal.delete_event", %{
        "href" => "/cal/other.ics",
        "summary" => "Other event"
      })

    {:ok, view, _html} = live(conn, "/approvals/#{requested.id}")

    assert has_element?(view, "#approval-detail", requested.id)
    assert has_element?(view, "#approval-assertion-hook[hidden]")
    refute has_element?(view, "#approvals[phx-hook]")
    assert has_element?(view, "#approval-#{requested.id}", "Requested event")

    assert has_element?(
             view,
             "#approval-#{requested.id} button[phx-click='approve_begin'][phx-value-id='#{requested.id}']"
           )

    refute has_element?(view, "#approval-#{other.id}")
    refute has_element?(view, "#approval-audit-#{other.id}")

    render_hook(view, "approve_begin", %{"id" => other.id})
    refute_push_event(view, "webauthn-get", %{})
    assert has_element?(view, ".tc-flash-error", "not available for review on this page")

    render_hook(view, "approve_begin", %{"id" => requested.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: challenge,
      rpId: "console.test"
    })

    assert request_id == requested.id
    assert is_binary(ceremony_nonce)
    assert is_binary(challenge)

    assert has_element?(
             view,
             "#approval-assertion-hook[data-ceremony-request-id='#{request_id}'][data-ceremony-nonce='#{ceremony_nonce}']"
           )
  end

  test "approval detail ignores a stale ceremony and completes the matching passkey in place", %{
    conn: conn
  } do
    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)

    {:ok, row} =
      Mcp.Approvals.stage("console.grant_auto_policy", %{
        "connection_id" => "client-detail",
        "tools" => ["alpaca.close_position"],
        "constraints" => %{"daily_count_cap" => 3},
        "expires_at" => nil,
        "created_by" => "console:owner"
      })

    {:ok, view, _html} = live(conn, "/approvals/#{row.id}")
    assert has_element?(view, "#approval-#{row.id}")

    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    assertion =
      signed_assertion(challenge, raw_id, priv, 2)
      |> Map.merge(%{
        "request_id" => request_id,
        "ceremony_nonce" => "stale-#{ceremony_nonce}"
      })

    render_hook(view, "approve_complete", assertion)

    assert Mcp.Approvals.get(row.id).status == "pending"
    assert has_element?(view, "#approval-#{row.id}")
    refute has_element?(view, "#approval-resolved-#{row.id}")

    render_hook(
      view,
      "approve_complete",
      Map.put(assertion, "ceremony_nonce", ceremony_nonce)
    )

    assert Mcp.Approvals.get(row.id).status == "executed"
    refute has_element?(view, "#approval-#{row.id}")

    assert has_element?(
             view,
             "#approval-resolved-#{row.id}[data-status='executed'] #approval-result-status",
             "executed successfully"
           )

    refute has_element?(view, "button[phx-click='approve_begin']")
    assert has_element?(view, ".tc-flash-info", "1 automation policy activated.")
  end

  test "approval detail times out a ceremony and ignores its late callback", %{conn: conn} do
    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)

    {:ok, row} =
      Mcp.Approvals.stage("console.grant_auto_policy", %{
        "connection_id" => "client-timeout",
        "tools" => ["alpaca.close_position"],
        "constraints" => %{"daily_count_cap" => 3},
        "expires_at" => nil,
        "created_by" => "console:owner"
      })

    {:ok, view, _html} = live(conn, "/approvals/#{row.id}")
    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    assert has_element?(view, "#approval-submit-#{row.id}[disabled]")
    assert has_element?(view, "#approval-ceremony-status-#{row.id}", "in progress")

    send(view.pid, {:approval_ceremony_timeout, request_id, ceremony_nonce})
    _ = :sys.get_state(view.pid)

    assert has_element?(view, ".tc-flash-error", "Passkey timed out")
    assert has_element?(view, "#approval-submit-#{row.id}:not([disabled])")
    refute has_element?(view, "#approval-ceremony-status-#{row.id}")

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    render_hook(
      view,
      "approve_complete",
      Map.merge(signed_assertion(challenge, raw_id, priv, 2), %{
        "request_id" => request_id,
        "ceremony_nonce" => ceremony_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "pending"
    assert has_element?(view, "#approval-#{row.id}")
    refute has_element?(view, "#approval-resolved-#{row.id}")
  end

  test "approval detail clears a browser error, retries, and ignores the stale callback", %{
    conn: conn
  } do
    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)

    {:ok, row} =
      Mcp.Approvals.stage("console.grant_auto_policy", %{
        "connection_id" => "client-browser-error",
        "tools" => ["alpaca.close_position"],
        "constraints" => %{"daily_count_cap" => 3},
        "expires_at" => nil,
        "created_by" => "console:owner"
      })

    {:ok, view, _html} = live(conn, "/approvals/#{row.id}")
    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: first_nonce
    })

    render_hook(view, "approve_error", %{
      "request_id" => request_id,
      "ceremony_nonce" => first_nonce,
      "message" => "This browser has no WebAuthn support.\u0000"
    })

    assert Mcp.Approvals.get(row.id).status == "pending"
    assert has_element?(view, ".tc-flash-error", "no WebAuthn support")
    assert has_element?(view, "#approval-submit-#{row.id}:not([disabled])")
    refute has_element?(view, "#approval-ceremony-status-#{row.id}")

    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: ^request_id,
      ceremony_nonce: second_nonce,
      challenge: encoded_challenge
    })

    refute first_nonce == second_nonce

    render_hook(view, "approve_error", %{
      "request_id" => request_id,
      "ceremony_nonce" => first_nonce,
      "message" => "stale cancellation"
    })

    assert has_element?(view, "#approval-submit-#{row.id}[disabled]")
    assert has_element?(view, "#approval-ceremony-status-#{row.id}", "in progress")

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    render_hook(
      view,
      "approve_complete",
      Map.merge(signed_assertion(challenge, raw_id, priv, 2), %{
        "request_id" => request_id,
        "ceremony_nonce" => second_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert has_element?(view, "#approval-resolved-#{row.id}[data-status='executed']")
  end

  test "approval detail aborts an active ceremony when another Console surface resolves it", %{
    conn: conn
  } do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/live-detail.ics"})
    {:ok, view, _html} = live(conn, "/approvals/#{row.id}")

    assert has_element?(view, "#approval-#{row.id}")
    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce
    })

    assert has_element?(view, "#approval-submit-#{row.id}[disabled]")
    assert {:ok, _row} = Mcp.Approvals.deny(row.id, principal: "console:other-tab")
    _ = :sys.get_state(view.pid)

    refute has_element?(view, "#approval-#{row.id}")
    assert has_element?(view, "#approval-assertion-hook:not([data-ceremony-nonce])")

    assert has_element?(
             view,
             "#approval-resolved-#{row.id}[data-status='denied'] #approval-result-status",
             "No effect was executed"
           )

    render_hook(view, "approve_complete", %{
      "request_id" => request_id,
      "ceremony_nonce" => ceremony_nonce,
      "credential_id" => "late",
      "authenticator_data" => "late",
      "signature" => "late",
      "client_data_json" => "late"
    })

    assert Mcp.Approvals.get(row.id).status == "denied"
    assert has_element?(view, "#approval-resolved-#{row.id}[data-status='denied']")
  end

  test "approval inbox keeps its active ceremony when a different row resolves", %{conn: conn} do
    {:ok, active} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/active-inbox.ics"})

    {:ok, other} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/other-inbox.ics"})

    {:ok, view, _html} = live(conn, "/approvals")
    render_hook(view, "approve_begin", %{"id" => active.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce
    })

    assert {:ok, _row} = Mcp.Approvals.deny(other.id, principal: "console:other-tab")
    _ = :sys.get_state(view.pid)

    assert Mcp.Approvals.get(active.id).status == "pending"
    assert has_element?(view, "#approval-submit-#{active.id}[disabled]")
    assert has_element?(view, "#approval-ceremony-status-#{active.id}", "in progress")

    assert has_element?(
             view,
             "#approval-assertion-hook[data-ceremony-request-id='#{request_id}'][data-ceremony-nonce='#{ceremony_nonce}']"
           )

    render_hook(view, "approve_error", %{
      "request_id" => request_id,
      "ceremony_nonce" => ceremony_nonce,
      "message" => "cancelled after isolation check"
    })

    assert has_element?(view, "#approval-submit-#{active.id}:not([disabled])")
  end

  test "approval detail deep link reports resolved and unknown requests without showing the inbox",
       %{conn: conn} do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/resolved.ics"})
    assert {:ok, _row} = Mcp.Approvals.deny(row.id)

    {:ok, resolved, _html} = live(conn, "/approvals/#{row.id}")

    assert has_element?(
             resolved,
             "#approval-resolved-#{row.id}[data-status='denied'].tc-approval-terminal",
             "rejected"
           )

    assert has_element?(resolved, "#approval-resolved-#{row.id} .tc-card-pad")
    refute has_element?(resolved, "button[phx-click='approve_begin']")

    {:ok, unknown, _html} = live(conn, "/approvals/not-a-request")
    assert has_element?(unknown, "#approval-not-found")
    refute has_element?(unknown, "[id^='approval-audit-']")
  end

  test "approval detail renders an expired request as a terminal state", %{conn: conn} do
    {:ok, row} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/expired.ics"}, ttl: 0)

    {:ok, view, _html} = live(conn, "/approvals/#{row.id}")

    assert has_element?(
             view,
             "#approval-resolved-#{row.id}[data-status='expired'] #approval-result-status",
             "fresh request is required"
           )

    refute has_element?(view, "#approval-#{row.id}")
    refute has_element?(view, "button[phx-click='approve_begin']")
  end

  test "approval detail distinguishes failed, claimed, and accepted outcomes", %{conn: conn} do
    {:ok, failed} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/failed.ics"})

    from(p in Mcp.Approvals.PendingAction, where: p.id == ^failed.id)
    |> Mcp.Repos.Approvals.update_all(
      set: [status: "executed", outcome_json: Jason.encode!(%{"ok" => false})]
    )

    {:ok, failed_view, _html} = live(conn, "/approvals/#{failed.id}")

    assert has_element?(
             failed_view,
             "#approval-resolved-#{failed.id}[data-status='executed'][data-outcome='failed']",
             "execution failed"
           )

    refute has_element?(failed_view, "button[phx-click='approve_begin']")

    {:ok, claimed} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/claimed.ics"})

    from(p in Mcp.Approvals.PendingAction, where: p.id == ^claimed.id)
    |> Mcp.Repos.Approvals.update_all(set: [status: "executed", outcome_json: nil])

    {:ok, claimed_view, _html} = live(conn, "/approvals/#{claimed.id}")

    assert has_element?(
             claimed_view,
             "#approval-resolved-#{claimed.id}[data-status='executed'][data-outcome='finalizing']",
             "Execution was claimed"
           )

    refute has_element?(claimed_view, "button[phx-click='approve_begin']")

    {:ok, accepted} =
      Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/accepted.ics"})

    from(p in Mcp.Approvals.PendingAction, where: p.id == ^accepted.id)
    |> Mcp.Repos.Approvals.update_all(
      set: [
        status: "approved",
        approved_at: Mcp.Approvals.now(),
        approved_by: "auto:test-client"
      ]
    )

    {:ok, accepted_view, _html} = live(conn, "/approvals/#{accepted.id}")

    assert has_element?(
             accepted_view,
             "#approval-resolved-#{accepted.id}[data-status='approved'][data-outcome='approved']",
             "execution has not reached a durable outcome"
           )

    refute render(accepted_view) =~ "Execution was claimed"
    refute has_element?(accepted_view, "button[phx-click='approve_begin']")
  end

  test "approval inbox renders a staged grant with nested constraints without crashing", %{
    conn: conn
  } do
    {:ok, _row} =
      Mcp.Approvals.stage("console.grant_auto_policy", %{
        "connection_id" => "client-x",
        "tool" => "cal.delete_event",
        "constraints" => %{"per_action_cap" => 1000.0},
        "expires_at" => nil,
        "created_by" => "console:owner"
      })

    {:ok, _view, html} = live(conn, "/approvals")
    assert html =~ "console.grant_auto_policy"
    assert html =~ "per_action_cap"
  end

  test "approve_begin pushes a webauthn-get event challenge-bound to the staged row", %{
    conn: conn
  } do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/7.ics"})
    {:ok, view, _html} = live(conn, "/approvals")

    render_hook(view, "approve_begin", %{"id" => row.id})

    assert_push_event(view, "webauthn-get", %{
      request_id: rid,
      challenge: ch,
      rpId: "console.test"
    })

    assert rid == row.id
    assert is_binary(ch)
  end

  test "an Approvals tab removes a request resolved from another Console surface", %{conn: conn} do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/8.ics"})
    {:ok, view, _html} = live(conn, "/approvals")
    selector = "#approvals button[phx-click='approve_begin'][phx-value-id='#{row.id}']"
    assert has_element?(view, selector)

    assert {:ok, _} = Mcp.Approvals.deny(row.id)
    _ = :sys.get_state(view.pid)
    refute has_element?(view, selector)
  end

  test "Approvals reports failed executor outcomes as failed rather than successful", %{
    conn: conn
  } do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/drift.ics"})

    row
    |> Ecto.Changeset.change(status: "approved")
    |> Mcp.Repos.Approvals.update!()

    assert {:error, :drift} = Mcp.Approvals.execute(row.id, fn _payload -> {:error, :drift} end)
    assert Mcp.Approvals.summary(Mcp.Approvals.get(row.id)).execution_ok == false

    {:ok, view, _html} = live(conn, "/approvals")
    audit_row = "#approval-audit-#{row.id}"

    assert has_element?(view, "#{audit_row} .tc-pill-off", "failed")
    refute has_element?(view, "#{audit_row} .tc-pill-ok")
  end

  test "a stale reject reports that the request was already resolved", %{conn: conn} do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/race.ics"})
    {:ok, view, _html} = live(conn, "/approvals")

    assert {:ok, _row} = Mcp.Approvals.deny(row.id, principal: "console:other-tab")
    _ = :sys.get_state(view.pid)

    render_hook(view, "reject", %{"id" => row.id})

    assert has_element?(view, ".tc-flash-error", "no longer pending")
    refute has_element?(view, ".tc-flash-info", "Request rejected")
  end

  test "a stale approve click does not launch WebAuthn for a resolved request", %{conn: conn} do
    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/cal/approve-race.ics"})
    {:ok, view, _html} = live(conn, "/approvals")

    assert {:ok, _row} = Mcp.Approvals.deny(row.id, principal: "console:other-tab")
    _ = :sys.get_state(view.pid)

    render_hook(view, "approve_begin", %{"id" => row.id})

    refute_push_event(view, "webauthn-get", %{})
    assert has_element?(view, ".tc-flash-error", "no longer pending")
  end

  test "Approvals visibly escapes control characters in effects and connection identities", %{
    conn: conn
  } do
    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-bidi",
      client_name: "Trusted\u202Etxt.exe",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })

    {:ok, row} =
      Mcp.Approvals.stage(
        "cal.delete_event",
        %{"href" => "/cal/42.ics", "summary" => "Dentist\u2066spoof\u2069\u0007"},
        connection_id: "client-bidi"
      )

    {:ok, view, _html} = live(conn, "/approvals")

    text =
      view
      |> element("#approval-#{row.id}")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert text =~ "\\u{202E}"
    assert text =~ "\\u{2066}"
    assert text =~ "\\u{2069}"
    assert text =~ "\\u{0007}"
    refute text =~ "\u202E"
    refute text =~ "\u2066"
    refute text =~ "\u2069"
    refute text =~ "\u0007"
  end

  test "automation page stages one exact grant and opens its in-place review", %{
    conn: conn
  } do
    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-x",
      client_name: "Trader",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })

    {:ok, view, html} = live(conn, "/automation")
    assert html =~ "policy ls -a"
    assert html =~ "alpaca.place_stock_order"

    # expiry and caps are optional (owner decision): this grant sets a per-action
    # cap but NO expiry, and still stages — the old floor would have rejected it.
    render_submit(element(view, "form[phx-submit=stage_grant]"), %{
      "connection_id" => "client-x",
      "tools" => %{"alpaca" => ["alpaca.place_stock_order", "alpaca.close_position"]},
      "caps" => %{"alpaca" => %{"per_action_cap" => "1000"}}
    })

    assert has_element?(
             view,
             "#automation-approval-dialog[role='dialog'][aria-modal='true'][data-return-focus='#automation-grant-submit'][data-fallback-focus='#grant-policy']"
           )

    # a console.grant_auto_policy action is staged with one grant per tool,
    # each carrying its MCP's constraints
    grant = Enum.find(Mcp.Approvals.list_pending(), &(&1.tool == "console.grant_auto_policy"))
    assert grant

    assert has_element?(
             view,
             "#approval-review-#{grant.id}",
             "Activate 2 delegated policies"
           )

    assert has_element?(view, "#approval-review-#{grant.id}", "do not expire")

    assert has_element?(
             view,
             "#approval-review-#{grant.id} details.tc-acc:not([open])"
           )

    payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(grant.id))

    assert Enum.map(payload["grants"], & &1["tool"]) == [
             "alpaca.place_stock_order",
             "alpaca.close_position"
           ]

    assert Enum.all?(payload["grants"], &(&1["constraints"]["per_action_cap"] == 1000.0))
    # no expiry was provided, and that is allowed now
    assert Enum.all?(payload["grants"], &is_nil(&1["expires_at"]))
  end

  test "a signed Automation approval activates policies once and reports no reviewed payload", %{
    conn: conn
  } do
    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-signed",
      client_name: "Signed trader",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })

    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/automation")

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-signed",
      "tools" => %{"alpaca" => ["alpaca.place_stock_order", "alpaca.close_position"]},
      "caps" => %{"alpaca" => %{"per_action_cap" => "1000"}}
    })

    [row] =
      Enum.filter(Mcp.Approvals.list_pending(), &(&1.tool == "console.grant_auto_policy"))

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

    assertion = signed_assertion(challenge, raw_id, priv, 2)

    render_hook(
      view,
      "inline_approval_complete",
      Map.merge(assertion, %{
        "request_id" => row.id,
        "ceremony_nonce" => ceremony_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert Enum.count(Mcp.Approvals.Policy.list(), &(&1.connection_id == "client-signed")) == 2
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", "2 automation policies activated.")

    flash = view |> element(".tc-flash-info") |> render()
    refute flash =~ "alpaca.place_stock_order"
    refute flash =~ "per_action_cap"
  end

  test "Automation review hold blocks an early passkey launch", %{conn: conn} do
    previous_hold = Application.get_env(:mcp, :approvals_min_human_seconds)
    Application.put_env(:mcp, :approvals_min_human_seconds, 10)

    on_exit(fn ->
      if is_nil(previous_hold) do
        Application.delete_env(:mcp, :approvals_min_human_seconds)
      else
        Application.put_env(:mcp, :approvals_min_human_seconds, previous_hold)
      end
    end)

    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-hold",
      client_name: "Held trader",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })

    {:ok, view, _html} = live(conn, "/automation")

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-hold",
      "tools" => %{"alpaca" => ["alpaca.close_position"]}
    })

    [row] = Mcp.Approvals.list_pending()
    assert has_element?(view, "#automation-approval-confirm[disabled]")
    assert has_element?(view, "#automation-approval-status", "review hold")

    render_hook(view, "inline_approval_begin", %{"id" => row.id})

    refute_push_event(view, "inline-approval-webauthn-get", %{})
    assert has_element?(view, "#automation-approval-error", "Review the exact change")
    assert Mcp.Approvals.get(row.id).status == "pending"
  end

  test "Automation reuses an exact request and ignores stale ceremony callbacks", %{conn: conn} do
    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-stale",
      client_name: "Stale callback test",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })

    _passkey = enroll_passkey_kp(sign_count: 1)
    {:ok, view, _html} = live(conn, "/automation")

    params = %{
      "connection_id" => "client-stale",
      "tools" => %{"alpaca" => ["alpaca.close_position"]}
    }

    render_submit(element(view, "#grant-policy"), params)
    [first] = Mcp.Approvals.list_pending()
    render_hook(view, "close_inline_approval", %{})
    render_submit(element(view, "#grant-policy"), params)

    assert [%{id: first_id}] = Mcp.Approvals.list_pending()
    assert first_id == first.id

    render_hook(view, "inline_approval_begin", %{"id" => first.id})

    assert_push_event(view, "inline-approval-webauthn-get", %{
      request_id: first_request_id,
      ceremony_nonce: first_nonce
    })

    render_hook(view, "inline_approval_error", %{
      "request_id" => first_request_id,
      "ceremony_nonce" => first_nonce,
      "message" => "cancelled"
    })

    render_hook(view, "discard_inline_approval", %{"id" => first.id})
    assert Mcp.Approvals.get(first.id).status == "denied"

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-stale",
      "tools" => %{"alpaca" => ["alpaca.place_stock_order"]}
    })

    [second] = Mcp.Approvals.list_pending()
    render_hook(view, "inline_approval_begin", %{"id" => second.id})

    assert_push_event(view, "inline-approval-webauthn-get", %{
      request_id: second_request_id,
      ceremony_nonce: second_nonce
    })

    render_hook(view, "inline_approval_error", %{
      "request_id" => first_request_id,
      "ceremony_nonce" => first_nonce,
      "message" => "late cancellation"
    })

    render_hook(view, "inline_approval_complete", %{
      "request_id" => first_request_id,
      "ceremony_nonce" => first_nonce
    })

    assert Mcp.Approvals.get(second.id).status == "pending"
    assert has_element?(view, "#automation-approval-dialog[aria-busy='true']")
    refute has_element?(view, "#automation-approval-error")

    render_hook(view, "inline_approval_error", %{
      "request_id" => second_request_id,
      "ceremony_nonce" => second_nonce,
      "message" => "cancelled"
    })

    assert has_element?(view, "#automation-approval-dialog[aria-busy='false']")
    assert has_element?(view, "#automation-approval-error", "cancelled")
    assert Mcp.Approvals.Policy.list() == []
  end

  test "Approve later keeps the policy row available for concise signed inbox completion", %{
    conn: conn
  } do
    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: "client-inbox",
      client_name: "Inbox trader",
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })

    %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
    {:ok, automation, _html} = live(conn, "/automation")

    render_submit(element(automation, "#grant-policy"), %{
      "connection_id" => "client-inbox",
      "tools" => %{"alpaca" => ["alpaca.close_position"]},
      "caps" => %{"alpaca" => %{"daily_count_cap" => "3"}}
    })

    [row] = Mcp.Approvals.list_pending()
    render_hook(automation, "close_inline_approval", %{})

    refute has_element?(automation, "#automation-approval-dialog")
    assert Mcp.Approvals.get(row.id).status == "pending"

    {:ok, inbox, _html} = live(conn, "/approvals")
    review = "#approval-review-#{row.id}"

    assert has_element?(inbox, review, "Activate 1 delegated policy")
    assert has_element?(inbox, "#{review} details.tc-acc:not([open])")
    assert has_element?(inbox, "#{review} pre.tc-approval-exact", "daily_count_cap")
    refute has_element?(inbox, "#approval-echo-#{row.id}")

    render_hook(inbox, "approve_begin", %{"id" => row.id})

    assert_push_event(inbox, "webauthn-get", %{
      request_id: request_id,
      ceremony_nonce: ceremony_nonce,
      challenge: encoded_challenge
    })

    assert request_id == row.id

    challenge =
      encoded_challenge
      |> Base.url_decode64!(padding: false)
      |> Mcp.Webauthn.authentication_challenge()

    render_hook(
      inbox,
      "approve_complete",
      Map.merge(signed_assertion(challenge, raw_id, priv, 2), %{
        "request_id" => row.id,
        "ceremony_nonce" => ceremony_nonce
      })
    )

    assert Mcp.Approvals.get(row.id).status == "executed"
    assert has_element?(inbox, ".tc-flash-info", "1 automation policy activated.")
    assert has_element?(inbox, "#approval-audit-#{row.id}[tabindex='-1']", "executed")

    flash = inbox |> element(".tc-flash-info") |> render()
    refute flash =~ "alpaca.close_position"
    refute flash =~ "daily_count_cap"
  end

  test "llm page renders the per-MCP model picker + cost table", %{conn: conn} do
    {:ok, view, html} = live(conn, "/llm")
    assert html =~ "model_per_context"
    assert html =~ "cost_per_context"
    assert html =~ "foodlog"
    assert html =~ "environment"
    assert html =~ "google/gemini-3.5-flash"
    assert has_element?(view, "#llm-model-environment")
    # calls tile is disambiguated as external LLM usage (not the bare "CALLS_MONTH")
    assert html =~ "EXTERNAL_LLM_CALLS_MONTH"
  end

  test "llm page charts + per-model breakdown reflect the ledger", %{conn: conn} do
    now = System.system_time(:second)

    Mcp.Repos.Llm.insert!(%Mcp.Llm.Call{
      at: now,
      provider: "openrouter",
      model: "anthropic/claude-haiku-4.5",
      context: "foodlog",
      task: "identify",
      total_tokens: 400,
      cost_usd: 0.05,
      status: "ok"
    })

    Mcp.Repos.Llm.insert!(%Mcp.Llm.Call{
      at: now,
      provider: "openrouter",
      model: "google/gemini-3.5-flash",
      context: "zettel",
      task: "summarize",
      total_tokens: 120,
      cost_usd: 0.01,
      status: "ok"
    })

    {:ok, _view, html} = live(conn, "/llm")

    # the new visual + per-model sections
    assert html =~ "cost_per_month"
    assert html =~ "cost_share"
    assert html =~ "cost_per_model"
    # charts are inline SVG (server-rendered, no JS)
    assert html =~ "<svg"
    # the per-model table surfaces the specific model that spent
    assert html =~ "anthropic/claude-haiku-4.5"
  end

  test "llm chart period switcher pins the bar chart to a calendar year", %{conn: conn} do
    # a call from an earlier calendar year — outside the rolling 12-month window,
    # so it is only reachable via the year switcher
    {:ok, dt} = DateTime.new(~D[2025-03-15], ~T[12:00:00], "Etc/UTC")

    Mcp.Repos.Llm.insert!(%Mcp.Llm.Call{
      at: DateTime.to_unix(dt),
      provider: "openrouter",
      model: "google/gemini-3.5-flash",
      context: "foodlog",
      task: "identify",
      total_tokens: 100,
      cost_usd: 0.02,
      status: "ok"
    })

    {:ok, view, html} = live(conn, "/llm")
    # the rolling default plus a per-year button for the year that has data
    assert html =~ "12mo"
    assert html =~ "phx-value-period=\"2025\""

    # switching to 2025 re-windows the chart to that calendar year
    html = view |> element("button[phx-value-period='2025']") |> render_click()
    assert html =~ "2025-01 → 2025-12"
  end

  test "settings page renders per-MCP credential groups", %{conn: conn} do
    {:ok, view, html} = live(conn, "/settings")
    assert html =~ "secrets ls"
    assert html =~ "email/"
    assert html =~ "SMTP password"
    # the health data-source providers are configurable here too
    assert html =~ "whoop/"
    assert html =~ "withings/"
    assert html =~ "Client secret"
    assert has_element?(view, "#set-location-ingest_token")
  end

  test "setting whoop client creds via Settings configures the provider (no redeploy)", %{
    conn: conn
  } do
    refute Mcp.Health.OAuth.configured?(:whoop)
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-whoop-client_id"), %{
      "context" => "whoop",
      "key" => "client_id",
      "value" => "wc-live"
    })

    render_submit(element(view, "#set-whoop-client_secret"), %{
      "context" => "whoop",
      "key" => "client_secret",
      "value" => "ws-live"
    })

    assert Mcp.Secrets.get("whoop", "client_secret") == "ws-live"
    assert Application.get_env(:mcp, :whoop_client_secret) == "ws-live"
    assert Mcp.Health.OAuth.configured?(:whoop)
  end

  test "setting a secret stores it encrypted and applies it to the live config", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-kagi-api_key"), %{
      "context" => "kagi",
      "key" => "api_key",
      "value" => "sk-test-xyz"
    })

    assert Mcp.Secrets.get("kagi", "api_key") == "sk-test-xyz"
    assert Application.get_env(:mcp, :kagi_api_key) == "sk-test-xyz"
  end

  test "requests page renders the log with filters", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/requests")
    assert html =~ "tail -f requests.log"
    assert html =~ "all clients"
  end

  test "requests: selecting a row expands its detail inline, beneath that row", %{conn: conn} do
    now = System.system_time(:second)

    # older row (renders last; its distinctive 4242ms marks the bottom of the table)
    Mcp.Repos.Audit.insert!(%Mcp.RequestLog.Entry{
      at: now - 100,
      client_id: "c-older",
      tool: "logbook_read",
      scope: "logbook:read",
      status: "ok",
      duration_ms: 4242,
      params_json: ~s({"q":"AAA"}),
      result_json: ~s({"ok":true})
    })

    # newer row (renders first/top)
    newer =
      Mcp.Repos.Audit.insert!(%Mcp.RequestLog.Entry{
        at: now,
        client_id: "c-newer",
        tool: "time_get_current_time",
        scope: "time:read",
        status: "ok",
        duration_ms: 11,
        params_json: ~s({"marker":"BBB_DETAIL_MARKER"}),
        result_json: ~s({"now":"x"})
      })

    {:ok, view, html0} = live(conn, "/requests")
    # rows are keyboard-operable + table headers are scoped (a11y)
    assert html0 =~ ~s(role="button")
    assert html0 =~ ~s(scope="col")
    assert html0 =~ ~s(phx-keydown="select")
    html = view |> element("tr[phx-value-id='#{newer.id}']") |> render_click()

    # the selected (top) row's detail is rendered …
    assert html =~ "BBB_DETAIL_MARKER"
    assert html =~ "4242ms"
    # … and it sits ABOVE the older row, i.e. inline beneath the selected row —
    # not appended at the end of the table (regression guard).
    assert elem(:binary.match(html, "BBB_DETAIL_MARKER"), 0) <
             elem(:binary.match(html, "4242ms"), 0)
  end

  test "requests: pretty detail highlights JSON and unwraps embedded JSON strings", %{conn: conn} do
    inner = Jason.encode!(%{"archived" => 0, "metal" => "gold"})
    envelope = Jason.encode!(%{"content" => [%{"type" => "text", "text" => inner}]})

    row =
      Mcp.Repos.Audit.insert!(%Mcp.RequestLog.Entry{
        at: System.system_time(:second),
        client_id: "c",
        tool: "parqet.get_portfolio",
        scope: "parqet:read",
        status: "ok",
        duration_ms: 2,
        params_json: ~s({"portfolio_id":"abc"}),
        result_json: envelope
      })

    {:ok, view, _html} = live(conn, "/requests")
    html = view |> element("tr[phx-value-id='#{row.id}']") |> render_click()

    # syntax-highlight spans are emitted …
    assert html =~ ~s(class="j-key")
    assert html =~ ~s(class="j-str")
    # … and the JSON-in-a-string payload is unwrapped, not shown as an escaped blob
    assert html =~ "«json»"
    assert html =~ "gold"
    refute html =~ ~S(\"metal\")
  end

  test "requests: a truncated response is coloured leniently, not shown as escaped soup", %{
    conn: conn
  } do
    inner =
      Jason.encode!(%{"count" => 2, "name" => "Example Lab", "marker" => "ferritin"})

    envelope = Jason.encode!(%{"content" => [%{"type" => "text", "text" => inner}]})
    # simulate the request-log body cap cutting the body mid-structure
    truncated = String.slice(envelope, 0, byte_size(envelope) - 12) <> "…[truncated]"

    row =
      Mcp.Repos.Audit.insert!(%Mcp.RequestLog.Entry{
        at: System.system_time(:second),
        client_id: "c",
        tool: "health.get_blood_panels",
        scope: "health:read",
        status: "ok",
        duration_ms: 2,
        params_json: ~s({"limit":2}),
        result_json: truncated
      })

    {:ok, view, _html} = live(conn, "/requests")
    html = view |> element("tr[phx-value-id='#{row.id}']") |> render_click()

    # coloured (spans emitted) and content preserved …
    assert html =~ ~s(class="j-key")
    assert html =~ "count"
    assert html =~ "ferritin"
    # … the truncation is flagged, and the escaped-backslash soup is gone
    assert html =~ "truncated"
    refute html =~ ~S(\")
  end

  test "data sources page groups every periodic remote service", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, "/data-sources")
    assert html =~ "datasources status"
    assert html =~ "Whoop"
    assert html =~ "Withings"
    assert has_element?(view, "#data-source-group-health", "Health")
    assert has_element?(view, "#data-source-group-finance", "Finance")
    assert has_element?(view, "#data-source-group-other", "Other")
    assert has_element?(view, "#data-source-group-health > .tc-source-list")
    assert has_element?(view, "#data-source-health-whoop.tc-source-card")
    assert has_element?(view, "#data-source-health-whoop > .tc-source-overview")
    assert has_element?(view, "#data-source-health-whoop > .tc-source-facts")
    assert has_element?(view, "#data-source-health-whoop > .tc-source-actions")
    assert has_element?(view, "#data-source-group-finance #data-source-parqet-parqet")
    assert has_element?(view, "#data-source-group-finance #data-source-scalable-scalable")
    assert has_element?(view, "#data-source-group-other #data-source-music-lastfm")

    assert has_element?(
             view,
             "#data-source-group-other #data-source-environment-location-forecast"
           )

    assert has_element?(view, "#data-source-group-other #data-source-environment-weather")
    assert has_element?(view, "#data-source-group-other #data-source-email-vault-ingest")
    assert has_element?(view, "#data-source-group-other #data-source-food-photo-analysis")
    assert has_element?(view, "#data-source-group-other #data-source-food-photo-archive")
    assert has_element?(view, "#data-source-group-other #data-source-llm-openrouter-models")
    assert has_element?(view, "#data-source-environment-weather-schedule", "every 6 hours")
    assert has_element?(view, "#data-source-environment-location-forecast", "Location forecast")
    assert has_element?(view, "#data-source-environment-weather-flow", "remote → local")
    assert has_element?(view, "#data-source-email-vault-ingest-recent", "outcome not tracked")

    refute has_element?(view, "#data-source-email-delivery")
    refute has_element?(view, "#email-delivery-attention")

    assert has_element?(
             view,
             "#data-source-food-photo-analysis-schedule",
             "after each logged meal"
           )

    assert has_element?(view, "#data-source-food-photo-analysis", "pending")
    refute has_element?(view, "#data-source-environment-weather-history")
    assert has_element?(view, "#data-source-music-lastfm")
    assert has_element?(view, "#data-source-music-lastfm-status", "not configured")
    assert has_element?(view, "#data-source-music-lastfm-settings[href='/settings']", "configure")
    refute has_element?(view, "#data-source-music-lastfm [target='_blank']")
    refute has_element?(view, "#data-source-music-lastfm [phx-click='disconnect']")
    assert has_element?(view, "#data-source-health-whoop-import-journal", "import journal CSV")
    assert has_element?(view, "#data-source-health-whoop-journal-data", "not imported yet")
    assert has_element?(view, "#data-source-health-whoop-journal-import", "not yet")
    refute has_element?(view, "#data-source-health-withings-import-journal")
    refute has_element?(view, "button[id$='-failures']")
    # no WHOOP_*/WITHINGS_*/PARQET_* creds in test ⇒ fail-closed "not configured"
    assert html =~ "not configured"
  end

  test "data sources describes disconnecting Scalable as revoking live access", %{conn: conn} do
    now = System.system_time(:second)

    %Mcp.Scalable.OAuthToken{}
    |> Mcp.Scalable.OAuthToken.changeset(%{
      access_token: "scalable-console-test-token",
      token_type: "Bearer",
      scope: "openid profile offline_access",
      expires_at: now + 3_600,
      obtained_at: now,
      updated_at: now,
      last_error: "Scalable token endpoint returned HTTP 503",
      last_error_at: now
    })
    |> Mcp.Repos.Scalable.insert!()

    {:ok, view, _html} = live(conn, "/data-sources")

    scalable_card =
      view
      |> element("#data-source-scalable-scalable")
      |> render()

    assert scalable_card =~ "reconnect to resume access"
    refute scalable_card =~ "reconnect to resume syncing"
    assert scalable_card =~ "provider scope"
    assert scalable_card =~ "openid profile offline_access"
    assert scalable_card =~ "connected · refresh errored"
    refute scalable_card =~ "last sync errored"
  end

  test "data sources surfaces uncertain email delivery only when it needs review", %{conn: conn} do
    Application.put_env(:mcp_web, :data_sources_reload_debounce_ms, 0)

    effect = %{
      "client_request_id" => "data-sources-unknown-send",
      "connection_id" => "conn-email",
      "from" => "owner@example.com",
      "to" => ["recipient@example.com"],
      "cc" => [],
      "recipients" => ["recipient@example.com"],
      "subject" => "Delivery check",
      "message_id" => "<data-sources-unknown-send@example.com>",
      "body" => "private body"
    }

    claim =
      effect
      |> Mcp.Email.SendClaim.from_effect(1_753_800_000)
      |> Map.put(:state, "outcome_unknown")

    {:ok, view, _html} = live(conn, "/data-sources")
    refute has_element?(view, "#email-delivery-attention")

    Mcp.Repos.Email.insert!(claim)
    Mcp.DataSources.Events.broadcast_email_delivery()

    assert eventually(fn ->
             has_element?(view, "#email-delivery-attention", "Email delivery needs review")
           end)

    assert has_element?(
             view,
             "#email-delivery-attention-review[href='/data-sources/email']",
             "review 1 message"
           )

    refute has_element?(view, "#data-source-email-delivery")
    refute render(view) =~ "private body"

    Mcp.Repos.Email.delete!(claim)
    Mcp.DataSources.Events.broadcast_email_delivery()

    assert eventually(fn -> not has_element?(view, "#email-delivery-attention") end)
  end

  test "data sources: WHOOP journal import modal is accessible and explains CSV scope", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/data-sources")

    html =
      view
      |> element("#data-source-health-whoop-import-journal")
      |> render_click()

    assert html =~ ~s(id="whoop-journal-import-dialog")
    assert html =~ ~s(role="dialog")
    assert html =~ ~s(aria-modal="true")
    assert html =~ ~s(aria-labelledby="whoop-journal-import-title")
    assert html =~ ~s(aria-describedby="whoop-journal-import-description")
    assert html =~ ~s(data-return-focus="#data-source-health-whoop-import-journal")
    assert html =~ "import WHOOP journal CSV"
    assert html =~ "Journal Entries CSV"
    assert html =~ "continue to come from the API"
    assert html =~ "Overlapping exports are safe"
    assert html =~ "missing row never deletes"
    assert html =~ ~s(id="whoop-journal-upload-trigger")
    assert html =~ ~s(role="button" tabindex="0")
    assert html =~ ~s(aria-label="WHOOP journal CSV file")

    assert [_, input_id] =
             Regex.run(~r/id="whoop-journal-upload-trigger" for="([^"]+)"/, html)

    assert has_element?(view, "##{input_id}[type='file'][name='whoop_journal']")
    refute html =~ "import submit"
  end

  test "data sources: WHOOP journal upload imports a synthetic German-header CSV", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/data-sources")
    render_click(element(view, "#data-source-health-whoop-import-journal"))

    html = upload_whoop_journal(view, "whoop_journal_de.csv", german_whoop_journal_csv())

    assert html =~ "import complete"
    assert html =~ "2 answers added"
    assert html =~ "0 updated"
    assert html =~ "0 unchanged"
    assert html =~ "0 unmapped"
    assert has_element?(view, "#data-source-health-whoop-journal-data", "2 answers · 1 cycle")

    journal_time = view |> element("#data-source-health-whoop-journal-import") |> render()
    assert journal_time =~ "ago" or journal_time =~ "in "

    assert Mcp.Repos.Health.aggregate("whoop_journal_cycles", :count, :id) == 1
    assert Mcp.Repos.Health.aggregate("whoop_journal_responses", :count, :id) == 2

    assert %{rows: [["whoop_journal_de.csv", "persönliche Notiz"]]} =
             Mcp.Repos.Health.query!(
               "SELECT f.filename, c.note FROM whoop_journal_import_files f CROSS JOIN whoop_journal_cycles c"
             )

    audit = Mcp.Repos.Approvals.all(Mcp.Approvals.ConsoleAuditEntry)
    assert [%{action: "whoop_journal_import", target: target}] = audit
    assert target =~ "sha256="
    assert target =~ "inserted=2"
    refute target =~ "whoop_journal_de.csv"
    refute target =~ "persönliche Notiz"
    refute target =~ System.tmp_dir!()
  end

  test "data sources: repeated WHOOP journal upload reports same-file no changes", %{
    conn: conn
  } do
    {:ok, first_view, _html} = live(conn, "/data-sources")
    render_click(element(first_view, "#data-source-health-whoop-import-journal"))

    upload_whoop_journal(
      first_view,
      "whoop_journal_overlap.csv",
      german_whoop_journal_csv()
    )

    {:ok, view, _html} = live(conn, "/data-sources")
    render_click(element(view, "#data-source-health-whoop-import-journal"))

    html = upload_whoop_journal(view, "whoop_journal_overlap.csv", german_whoop_journal_csv())

    assert html =~ "already imported"
    assert html =~ "2 answers were processed previously"
    assert html =~ "no changes"
  end

  test "data sources: WHOOP journal parser error stays in the modal for retry", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/data-sources")
    render_click(element(view, "#data-source-health-whoop-import-journal"))

    html = upload_whoop_journal(view, "not_whoop.csv", "Name,Wert\nfoo,bar\n")

    assert html =~ ~s(id="whoop-journal-import-dialog")
    assert html =~ ~s(role="alert")
    assert html =~ "Choose the Journal Entries CSV from the WHOOP export"
    assert html =~ "choose CSV"
  end

  test "data sources: Weather shows durable sync status without fake history", %{conn: conn} do
    enable_environment_source_for_test()
    now_ms = System.system_time(:millisecond)

    {:ok, _state} =
      Mcp.Environment.record_sync_state("weather", %{
        last_run_at: now_ms,
        last_success_at: now_ms - 60_000,
        last_error: "Open-Meteo temporarily unavailable",
        last_row_count: 12
      })

    {:ok, view, _html} = live(conn, "/data-sources")

    assert has_element?(view, "#data-source-environment-weather-status", "partial")
    assert has_element?(view, "#data-source-environment-weather-recent", "partial · tried")
    assert has_element?(view, "#data-source-environment-weather-error", "temporarily unavailable")
    assert has_element?(view, "#data-source-environment-weather-settings", "view records")
    refute has_element?(view, "#data-source-environment-weather-history")
  end

  test "data sources: recent failures open as redacted history without changing current health",
       %{
         conn: conn
       } do
    enable_environment_source_for_test()
    now = System.system_time(:millisecond)

    assert {:ok, _failure} =
             Mcp.SyncFailures.record(%{
               mcp: "environment",
               source_id: "weather",
               resource: "forecast",
               outcome: "partial",
               summary: "forecast refresh failed access_token=top-secret",
               errors: [
                 %{
                   resource: "air_quality",
                   phase: "fetch",
                   kind: "http",
                   http_status: 503,
                   code: "temporarily_unavailable",
                   message: "GET https://example.com/forecast?api_key=top-secret returned 503"
                 }
               ],
               row_count: 7,
               duration_ms: 1_250,
               occurred_at: now
             })

    {:ok, _state} =
      Mcp.Environment.record_sync_state("weather", %{
        last_run_at: now + 1,
        last_success_at: now + 1,
        last_error: nil,
        last_row_count: 7
      })

    {:ok, view, html} = live(conn, "/data-sources")

    assert html =~ "scheduled"

    assert has_element?(
             view,
             "#data-source-environment-weather-failures",
             "view recent failures (1)"
           )

    refute html =~ "top-secret"

    modal =
      view
      |> element("#data-source-environment-weather-failures")
      |> render_click()

    assert modal =~ ~s(id="sync-failure-dialog")
    assert modal =~ ~s(role="dialog")
    assert modal =~ "recent failures · Weather"
    assert modal =~ "partial"
    assert modal =~ "forecast"
    assert modal =~ "air_quality · fetch"

    assert has_element?(
             view,
             "#sync-failure-dialog > .tc-modal.tc-modal-scroll"
           )

    assert has_element?(
             view,
             "#sync-failure-dialog-body.tc-modal-body.tc-modal-scroll-region[role='region'][aria-label='Recent sync failures'][tabindex='0']"
           )

    assert has_element?(
             view,
             "#sync-failure-dialog > .tc-modal > .tc-modal-actions #sync-failure-dialog-close"
           )

    assert has_element?(
             view,
             "#sync-failure-list .tc-sync-failure-component-head span",
             "HTTP 503 · code temporarily_unavailable"
           )

    assert modal =~ "rows 7"
    assert modal =~ "duration 1.3s"
    assert modal =~ "[REDACTED]"
    refute modal =~ "top-secret"
    refute modal =~ "api_key="

    closed = view |> element("#sync-failure-dialog-close") |> render_click()
    refute closed =~ ~s(id="sync-failure-dialog")
  end

  test "data sources: Last.fm indicator distinguishes history progress, completion, and errors",
       %{
         conn: conn
       } do
    Application.put_env(:mcp, :lastfm_adapter_enabled, true)
    Application.put_env(:mcp, :lastfm_username, "example_listener")
    Application.put_env(:mcp, :lastfm_api_key, "test-key")

    now_ms = System.system_time(:millisecond)
    {:ok, _state} = Mcp.Music.begin_backfill(1_600_000_000, username: "example_listener")

    {:ok, _state} =
      Mcp.Music.put_sync_state("backfill", %{
        status: "running",
        next_page: 5,
        total_pages: 20,
        last_run_at: now_ms,
        last_success_at: now_ms
      })

    {:ok, _state} =
      Mcp.Music.record_sync("incremental", %{
        status: "complete",
        last_run_at: now_ms,
        last_success_at: now_ms,
        last_error: nil
      })

    {:ok, view, _html} = live(conn, "/data-sources")
    assert has_element?(view, "#data-source-music-lastfm-status", "history in progress")
    assert has_element?(view, "#data-source-music-lastfm-account", "example_listener")
    assert has_element?(view, "#data-source-music-lastfm-recent", "ok ·")
    assert has_element?(view, "#data-source-music-lastfm-history", "20% · 4/20 pages")
    assert has_element?(view, "#data-source-music-lastfm-settings", "edit settings")

    {:ok, _state} =
      Mcp.Music.complete_backfill(%{next_page: 21, total_pages: 20, rows_imported: 4_000})

    view |> element("#data-sources-refresh") |> render_click()
    assert has_element?(view, "#data-source-music-lastfm-status", "scheduled")
    assert has_element?(view, "#data-source-music-lastfm-history", "complete")

    {:ok, _state} =
      Mcp.Music.record_sync("incremental", %{
        status: "error",
        last_run_at: now_ms + 1_000,
        last_error: "Last.fm temporarily unavailable"
      })

    view |> element("#data-sources-refresh") |> render_click()
    assert has_element?(view, "#data-source-music-lastfm-status", "needs attention")
    assert has_element?(view, "#data-source-music-lastfm-error", "temporarily unavailable")
  end

  test "data sources: a linked Parqet requires disconnect before another connection", %{
    conn: conn
  } do
    Application.put_env(:mcp, :parqet_client_id, "pc")
    on_exit(fn -> Application.delete_env(:mcp, :parqet_client_id) end)

    iso = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    Mcp.Repos.Parqet.query!(
      "INSERT INTO parqet_tokens (id, access_token, refresh_token, token_type, scope, expires_at, obtained_at, updated_at) VALUES (1, 'at', 'rt', 'Bearer', 'portfolio:read', ?, ?, ?)",
      [iso, now, now]
    )

    {:ok, view, html} = live(conn, "/data-sources")
    assert html =~ "Parqet"
    assert has_element?(view, "#data-source-parqet-parqet-flow", "local → remote")
    assert has_element?(view, "#data-source-parqet-parqet", "outcome not tracked")
    refute has_element?(view, "#data-source-parqet-parqet-connect")
    refute html =~ "/oauth/parqet/start?k="

    render_hook(view, "disconnect", %{"mcp" => "parqet", "id" => "parqet"})
    refute Mcp.Parqet.Oauth.connected?()
    assert render(view) =~ "Disconnected parqet"
  end

  test "data sources: a configured + linked provider offers neutral re-authorization", %{
    conn: conn
  } do
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :whoop_adapter_enabled, true)

    {:ok, _} =
      Mcp.Health.Providers.save_tokens(:whoop, %{
        access_token: "a",
        refresh_token: "r",
        expires_at: System.system_time(:millisecond) + 3_600_000,
        scope: "read:recovery"
      })

    {:ok, view, html} = live(conn, "/data-sources")
    assert html =~ "connected"
    assert html =~ "/oauth/whoop/start?k="
    assert has_element?(view, "#data-source-health-whoop-connect.tc-btn-ghost", "re-authorize")

    assert has_element?(
             view,
             "#data-source-health-whoop-import-journal.tc-btn-ghost",
             "import journal CSV"
           )

    assert has_element?(view, "#data-source-health-whoop-actions.tc-source-actions")

    assert has_element?(
             view,
             "#data-source-health-whoop [phx-click='disconnect'].tc-source-disconnect",
             "disconnect"
           )

    render_hook(view, "disconnect", %{"mcp" => "health", "id" => "whoop"})
    refute Mcp.Health.Providers.connected?(:whoop)
    assert render(view) =~ "Disconnected whoop"
  end

  test "data sources: re-authorization updates live from old error through fresh sync", %{
    conn: conn
  } do
    Application.put_env(:mcp_web, :data_sources_reload_debounce_ms, 0)
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :whoop_adapter_enabled, true)
    now = System.system_time(:millisecond)

    token = %{
      access_token: "old-access",
      refresh_token: "old-refresh",
      expires_at: now + 3_600_000,
      scope: "offline read:recovery"
    }

    assert {:ok, _} = Mcp.Health.Providers.save_tokens(:whoop, token)

    assert {:ok, _} =
             Mcp.Health.Providers.record_sync("whoop", "cycles_workouts", %{
               last_run_at: now,
               last_error: "old token refresh failed",
               last_row_count: 0
             })

    assert {:ok, _} =
             Mcp.SyncFailures.record(%{
               mcp: "health",
               source_id: "whoop",
               resource: "cycles_workouts",
               outcome: "failed",
               summary: "old token refresh failed",
               errors: [%{phase: "oauth_refresh", message: "refresh rejected"}],
               row_count: 0,
               duration_ms: 25,
               occurred_at: now
             })

    {:ok, view, _html} = live(conn, "/data-sources")
    assert has_element?(view, "#data-source-health-whoop-status", "last sync errored")
    assert has_element?(view, "#data-source-health-whoop-error", "old token refresh failed")
    assert has_element?(view, "#data-source-health-whoop-failures", "view recent failures (1)")

    assert {:ok, authorization} =
             Mcp.Health.Providers.save_authorization_tokens(:whoop, %{
               token
               | access_token: "fresh-access",
                 refresh_token: "fresh-refresh"
             })

    Mcp.DataSources.Events.broadcast("health", "whoop")

    assert eventually(fn ->
             has_element?(
               view,
               "#data-source-health-whoop-status[role='status'][aria-live='polite'][aria-atomic='true']",
               "connected · awaiting sync"
             )
           end)

    assert has_element?(view, "#data-source-health-whoop-recent", "awaiting fresh sync")
    assert has_element?(view, "#data-source-health-whoop-actions", "awaiting a fresh sync")
    refute has_element?(view, "#data-source-health-whoop-error")
    refute has_element?(view, "#data-source-health-whoop-connect")
    assert has_element?(view, "#data-source-health-whoop-failures", "view recent failures (1)")

    synced_at = now + 1_000

    assert {:ok, _} =
             Mcp.Health.Providers.record_sync("whoop", "cycles_workouts", %{
               authorization_version: authorization.authorization_version,
               last_run_at: synced_at,
               last_success_at: synced_at,
               last_error: nil,
               last_row_count: 5
             })

    assert eventually(fn ->
             has_element?(view, "#data-source-health-whoop-status", "connected") and
               not has_element?(view, "#data-source-health-whoop-status", "awaiting")
           end)

    assert has_element?(view, "#data-source-health-whoop-connect", "re-authorize")
    assert has_element?(view, "#data-source-health-whoop-failures", "view recent failures (1)")
  end

  test "data sources: lifecycle events debounce known sources and restart pending polling", %{
    conn: conn
  } do
    Application.put_env(:mcp_web, :data_sources_reload_debounce_ms, 60_000)
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :whoop_adapter_enabled, true)
    now = System.system_time(:millisecond)

    token = %{
      access_token: "access-1",
      refresh_token: "refresh-1",
      expires_at: now + 3_600_000,
      scope: "offline read:recovery"
    }

    assert {:ok, authorization} =
             Mcp.Health.Providers.save_authorization_tokens(:whoop, token)

    assert {:ok, _} =
             Mcp.Health.Providers.record_sync("whoop", "cycles_workouts", %{
               authorization_version: authorization.authorization_version,
               last_run_at: now,
               last_success_at: now,
               last_error: nil,
               last_row_count: 5
             })

    {:ok, view, _html} = live(conn, "/data-sources")
    assert has_element?(view, "#data-source-health-whoop-status", "connected")

    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.assigns.pending_refresh_attempts, 30)
    end)

    assert {:ok, _authorization} =
             Mcp.Health.Providers.save_authorization_tokens(:whoop, %{
               token
               | access_token: "access-2",
                 refresh_token: "refresh-2"
             })

    send(view.pid, {:data_source_updated, "unknown", "not-displayed"})
    send(view.pid, :reload_data_sources)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#data-source-health-whoop-status", "connected")
    refute has_element?(view, "#data-source-health-whoop-status", "awaiting")

    send(view.pid, {:data_source_updated, "health", "whoop"})
    send(view.pid, {:data_source_updated, "health", "whoop"})

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.pending_refresh_attempts == 0
    assert MapSet.to_list(state.socket.assigns.event_reload_sources) == [{"health", "whoop"}]
    assert is_reference(state.socket.assigns.event_reload_ref)

    # The first timer stays fixed and the authoritative state remains unchanged
    # until its single coalesced reload runs.
    assert has_element?(view, "#data-source-health-whoop-status", "connected")
    refute has_element?(view, "#data-source-health-whoop-status", "awaiting")

    send(view.pid, :reload_data_sources)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#data-source-health-whoop-status", "awaiting sync")

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.event_reload_ref == nil
    assert MapSet.size(state.socket.assigns.event_reload_sources) == 0
    assert is_reference(state.socket.assigns.pending_refresh_ref)
  end

  defp upload_whoop_journal(view, name, content) do
    view
    |> file_input("#whoop-journal-import-form", :whoop_journal, [
      %{name: name, content: content, type: "text/csv"}
    ])
    |> render_upload(name)
  end

  defp german_whoop_journal_csv do
    """
    Startzeit des Zyklus,Endzeit des Zyklus,Zeitzone des Zyklus,Fragetext,Beantwortet mit Ja,Anmerkungen
    2026-07-17T22:30:00+02:00,2026-07-18T22:45:00+02:00,UTC+02:00,Alkohol konsumiert?,false,persönliche Notiz
    2026-07-17T22:30:00+02:00,2026-07-18T22:45:00+02:00,UTC+02:00,Genug Wasser getrunken?,true,persönliche Notiz
    """
  end

  describe "per-connection scope editing" do
    setup do
      now = System.system_time(:second)

      Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
        client_id: "c-scope",
        client_name: "Claude",
        redirect_uris: "x",
        client_id_issued_at: now
      })

      Mcp.Repos.Auth.insert!(%Mcp.Auth.Token{
        client_id: "c-scope",
        access_token_hash: "h-scope",
        refresh_token_hash: "r-scope",
        scope: "time:read",
        sub: "owner",
        family_id: "f-scope",
        access_expires_at: now + 3600,
        refresh_expires_at: now + 7200
      })

      :ok
    end

    test "adding only ordinary read/write scopes applies immediately to the token", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "logbook:read", "logbook:write"]
      })

      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "logbook:read logbook:write time:read"
      refute has_element?(view, "#scope-approval-dialog")
      assert Mcp.Approvals.list_pending() == []
    end

    test "adding financial provider scopes stages the exact grant without changing the token", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/connections")

      requested = [
        "time:read",
        "parqet:read",
        "parqet:write",
        "alpaca:read",
        "scalable:read",
        "scalable:write"
      ]

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => requested
      })

      assert has_element?(
               view,
               "#scope-approval-dialog[role='dialog'][aria-modal='true']",
               "scalable:read"
             )

      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "time:read"

      [row] =
        Enum.filter(
          Mcp.Approvals.list_pending(),
          &(&1.tool == "console.set_connection_scopes")
        )

      payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

      assert payload["previous_scopes"] == ["time:read"]

      assert payload["added"] ==
               Enum.sort([
                 "parqet:read",
                 "parqet:write",
                 "alpaca:read",
                 "scalable:read",
                 "scalable:write"
               ])

      assert payload["scopes"] == Enum.sort(requested)
    end

    test "a stale connection edit cannot restore a removed financial scope", %{conn: conn} do
      assert {:ok, _} =
               Mcp.Console.set_connection_scopes("c-scope", ["time:read", "scalable:read"])

      {:ok, view, _html} = live(conn, "/connections")

      # Another tab removes the grandfathered financial scope after this view has
      # loaded. The stale view still believes retaining it is not an addition.
      assert {:ok, _} = Mcp.Console.set_connection_scopes("c-scope", ["time:read"])

      html =
        render_hook(view, "apply_scopes", %{
          "client_id" => "c-scope",
          "scopes" => ["time:read", "scalable:read"]
        })

      assert html =~ "connection scopes changed in another tab"
      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "time:read"
      assert Mcp.Approvals.list_pending() == []

      # The drift response refreshes the view. Repeating the request now sees the
      # financial scope as an addition and stages it for passkey review.
      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "scalable:read"]
      })

      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "time:read"

      [row] =
        Enum.filter(
          Mcp.Approvals.list_pending(),
          &(&1.tool == "console.set_connection_scopes")
        )

      payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
      assert payload["previous_scopes"] == ["time:read"]
      assert payload["added"] == ["scalable:read"]
    end

    test "a repeated sensitive edit stages once and completes in the in-place passkey dialog", %{
      conn: conn
    } do
      %{raw_id: raw_id, priv: priv} = enroll_passkey_kp(sign_count: 1)
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "email:send"]
      })

      assert has_element?(
               view,
               "#scope-approval-dialog[role='dialog'][aria-modal='true']",
               "email:send"
             )

      assert has_element?(
               view,
               "#scope-approval-dialog[data-return-focus='#scope-review-oauth-c-scope'][data-fallback-focus='#scope-apply-oauth-c-scope']"
             )

      assert has_element?(view, "#scope-approval-confirm")
      assert has_element?(view, "#scope-pending-oauth-c-scope")
      assert has_element?(view, "#scopes-c-scope fieldset[disabled]")

      # A second delivery (or another click before the patch is painted) reopens
      # the same row instead of multiplying the inbox.
      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["email:send", "time:read"]
      })

      # token is unchanged until the staged grant is approved with a passkey
      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "time:read"

      [row] =
        Enum.filter(
          Mcp.Approvals.list_pending(),
          &(&1.tool == "console.set_connection_scopes")
        )

      payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()
      assert payload["previous_scopes"] == ["time:read"]
      assert payload["added"] == ["email:send"]
      assert payload["scopes"] == ["email:send", "time:read"]

      render_hook(view, "scope_approve_begin", %{"id" => row.id})

      assert_push_event(view, "scope-webauthn-get", %{
        request_id: request_id,
        ceremony_nonce: ceremony_nonce,
        challenge: encoded_challenge
      })

      assert request_id == row.id

      challenge =
        encoded_challenge
        |> Base.url_decode64!(padding: false)
        |> Mcp.Webauthn.authentication_challenge()

      assertion = signed_assertion(challenge, raw_id, priv, 2)

      render_hook(
        view,
        "scope_approve_complete",
        Map.merge(assertion, %{
          "request_id" => row.id,
          "ceremony_nonce" => ceremony_nonce
        })
      )

      assert Mcp.Approvals.get(row.id).status == "executed"
      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "email:send time:read"
      refute has_element?(view, "#scope-approval-dialog")
      refute has_element?(view, "#scope-pending-oauth-c-scope")
    end

    test "approve later preserves the inbox row; browser failure remains retryable; discard clears it",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "email:send"]
      })

      [row] = Mcp.Approvals.list_pending()
      render_hook(view, "close_scope_approval", %{})
      refute has_element?(view, "#scope-approval-dialog")
      assert Mcp.Approvals.get(row.id).status == "pending"
      assert has_element?(view, "#scope-review-oauth-c-scope")

      render_hook(view, "review_scope_approval", %{"id" => row.id})

      render_hook(view, "scope_approve_begin", %{"id" => row.id})

      assert_push_event(view, "scope-webauthn-get", %{
        request_id: request_id,
        ceremony_nonce: ceremony_nonce
      })

      render_hook(view, "scope_approve_error", %{
        "request_id" => request_id,
        "ceremony_nonce" => ceremony_nonce,
        "message" => "cancelled"
      })

      assert has_element?(view, "#scope-approval-error", "Nothing changed")
      assert Mcp.Approvals.get(row.id).status == "pending"

      render_hook(view, "discard_scope_approval", %{"id" => row.id})
      assert Mcp.Approvals.get(row.id).status == "denied"
      refute has_element?(view, "#scope-approval-dialog")
      refute has_element?(view, "#scope-pending-oauth-c-scope")
      [tok] = Mcp.Repos.Auth.all(Mcp.Auth.Token)
      assert tok.scope == "time:read"
    end

    test "stale WebAuthn callbacks cannot mutate a newer scope ceremony", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "email:send"]
      })

      [first] = Mcp.Approvals.list_pending()
      render_hook(view, "scope_approve_begin", %{"id" => first.id})

      assert_push_event(view, "scope-webauthn-get", %{
        request_id: first_request_id,
        ceremony_nonce: first_nonce
      })

      assert {:ok, _} = Mcp.Approvals.deny(first.id)
      _ = :sys.get_state(view.pid)
      refute has_element?(view, "#scope-approval-dialog")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "bank:read"]
      })

      [second] = Mcp.Approvals.list_pending()
      render_hook(view, "scope_approve_begin", %{"id" => second.id})

      assert_push_event(view, "scope-webauthn-get", %{
        request_id: second_request_id,
        ceremony_nonce: second_nonce
      })

      render_hook(view, "scope_approve_error", %{
        "request_id" => first_request_id,
        "ceremony_nonce" => first_nonce,
        "message" => "late cancellation"
      })

      render_hook(view, "scope_approve_complete", %{
        "request_id" => first_request_id,
        "ceremony_nonce" => first_nonce
      })

      assert has_element?(view, "#scope-approval-dialog[aria-busy='true']")
      refute has_element?(view, "#scope-approval-error")

      render_hook(view, "scope_approve_error", %{
        "request_id" => second_request_id,
        "ceremony_nonce" => second_nonce,
        "message" => "cancelled"
      })

      assert has_element?(view, "#scope-approval-dialog[aria-busy='false']")
      assert has_element?(view, "#scope-approval-error", "cancelled")
    end

    test "an expired scope request is swept before WebAuthn launches", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "email:send"]
      })

      [row] = Mcp.Approvals.list_pending()

      from(p in Mcp.Approvals.PendingAction, where: p.id == ^row.id)
      |> Mcp.Repos.Approvals.update_all(set: [expires_at: Mcp.Approvals.now() - 1])

      render_hook(view, "scope_approve_begin", %{"id" => row.id})

      refute_push_event(view, "scope-webauthn-get", %{})
      assert Mcp.Approvals.get(row.id).status == "expired"
      refute has_element?(view, "#scope-approval-dialog")
      refute has_element?(view, "#scope-pending-oauth-c-scope")
    end

    test "manual refresh drops an expired scope request from the local pending state", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "email:send"]
      })

      [row] = Mcp.Approvals.list_pending()

      from(p in Mcp.Approvals.PendingAction, where: p.id == ^row.id)
      |> Mcp.Repos.Approvals.update_all(set: [expires_at: Mcp.Approvals.now() - 1])

      render_hook(view, "refresh", %{})

      refute has_element?(view, "#scope-approval-dialog")
      refute has_element?(view, "#scope-pending-oauth-c-scope")
      refute has_element?(view, "#scopes-c-scope fieldset[disabled]")
    end

    test "concurrent tabs stage at most one pending scope request per target", %{conn: conn} do
      {:ok, first_view, _html} = live(conn, "/connections")
      {:ok, second_view, _html} = live(conn, "/connections")

      tasks = [
        Task.async(fn ->
          render_hook(first_view, "apply_scopes", %{
            "client_id" => "c-scope",
            "scopes" => ["time:read", "email:send"]
          })
        end),
        Task.async(fn ->
          render_hook(second_view, "apply_scopes", %{
            "client_id" => "c-scope",
            "scopes" => ["time:read", "bank:read"]
          })
        end)
      ]

      Enum.each(tasks, &Task.await(&1, 5_000))

      assert [_row] =
               Enum.filter(
                 Mcp.Approvals.list_pending(),
                 &(&1.tool == "console.set_connection_scopes")
               )

      assert has_element?(first_view, "#scope-pending-oauth-c-scope")
      assert has_element?(second_view, "#scope-pending-oauth-c-scope")
    end

    test "approve later leaves the same request available in the Approvals inbox", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/connections")

      render_hook(view, "apply_scopes", %{
        "client_id" => "c-scope",
        "scopes" => ["time:read", "email:send"]
      })

      [row] = Mcp.Approvals.list_pending()
      render_hook(view, "close_scope_approval", %{})

      {:ok, inbox, _html} = live(conn, "/approvals")

      assert has_element?(
               inbox,
               "#approvals button[phx-click='approve_begin'][phx-value-id='#{row.id}']"
             )
    end
  end

  test "choosing a model per MCP persists an allow-list-validated override", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/llm")

    render_change(
      form(view, "#llm-model-foodlog", %{context: "foodlog", model: "google/gemini-3.5-pro"})
    )

    assert Mcp.Llm.Overrides.model_for("foodlog", nil) == "google/gemini-3.5-pro"

    # selecting the default option clears the override
    render_change(form(view, "#llm-model-foodlog", %{context: "foodlog", model: ""}))
    assert Mcp.Llm.Overrides.model_for("foodlog", nil) == nil
  end

  defp enable_environment_source_for_test do
    previous_enabled = Application.fetch_env(:mcp, :environment_sync_enabled)
    previous_home = Application.fetch_env(:mcp, :environment_home_location)

    Application.put_env(:mcp, :environment_sync_enabled, true)
    Application.put_env(:mcp, :environment_home_location, "Example City")

    on_exit(fn ->
      restore_app_env(:environment_sync_enabled, previous_enabled)
      restore_app_env(:environment_home_location, previous_home)
    end)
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

  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_app_env(key, :error), do: Application.delete_env(:mcp, key)
end
