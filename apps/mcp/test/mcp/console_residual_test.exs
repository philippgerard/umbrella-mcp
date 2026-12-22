defmodule Mcp.ConsoleResidualTest do
  @moduledoc "Residual branches of the Console read-models + the RequestLog writer."
  use ExUnit.Case, async: false

  alias Mcp.Console
  alias Mcp.RequestLog
  alias Mcp.RequestLog.Entry
  alias Mcp.Repos.Auth, as: AuthRepo
  alias Mcp.Repos.Audit, as: AuditRepo
  alias Mcp.Auth.{AuthCode, Client, Token}

  setup do
    a = Ecto.Adapters.SQL.Sandbox.start_owner!(AuthRepo, shared: true)
    b = Ecto.Adapters.SQL.Sandbox.start_owner!(AuditRepo, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(a)
      Ecto.Adapters.SQL.Sandbox.stop_owner(b)
    end)

    :ok
  end

  # ── console: helpers ────────────────────────────────────────────────────────────

  defp client!(id, name \\ "App") do
    {:ok, c} = AuthRepo.insert(%Client{client_id: id, client_name: name, redirect_uris: "x"})
    c
  end

  defp token!(attrs) do
    base = %{
      access_token_hash: "h" <> Integer.to_string(System.unique_integer([:positive])),
      family_id: "fam-abcdef-rest",
      revoked: false
    }

    {:ok, t} = AuthRepo.insert(struct(%Token{}, Map.merge(base, Map.new(attrs))))
    t
  end

  # ── console: connection/1 ───────────────────────────────────────────────────────

  test "connection/1 is nil for an unknown client_id" do
    assert Console.connection("ghost") == nil
  end

  test "connection/1 shapes the client, its tokens, and the active grant" do
    now = System.system_time(:second)
    client!("cid-one", "Solo")

    token!(
      client_id: "cid-one",
      access_token_hash: "abcdefgh" <> String.duplicate("z", 32),
      family_id: "family-1234567890",
      scope: "parqet:read cron:read",
      sub: "owner",
      resource: "https://x/mcp",
      access_expires_at: now + 3600,
      refresh_expires_at: now + 86_400
    )

    token!(
      client_id: "cid-one",
      scope: "parqet:read",
      access_expires_at: now + 1800,
      refresh_expires_at: now + 86_400
    )

    conn = Console.connection("cid-one")
    assert conn.client_name == "Solo"
    assert conn.redirect_uris == ["x"]
    assert conn.status == :active
    assert conn.active_tokens == 2
    assert conn.total_tokens == 2
    assert conn.revoked_tokens == 0
    assert conn.scopes == ["cron:read", "parqet:read"]
    # next_access_expiry is the soonest active access expiry
    assert conn.next_access_expiry == now + 1800
    assert is_integer(conn.last_issued)

    shaped = Enum.find(conn.tokens, &(&1.family_id == "family-1"))
    assert shaped.access_prefix == "abcdefgh"
    assert shaped.sub == "owner"
    assert shaped.resource == "https://x/mcp"
    assert shaped.access_active and shaped.refresh_active
    # shape_token keeps the token's stored scope order (not re-sorted)
    assert shaped.scopes == ["parqet:read", "cron:read"]
  end

  # ── console: status branches + nil-scope shaping ────────────────────────────────

  test "connections expose :revoked, :no_tokens and a nil-scope token" do
    now = System.system_time(:second)

    client!("cid-revoked", "Gone")

    token!(
      client_id: "cid-revoked",
      scope: "parqet:read",
      access_expires_at: now + 3600,
      refresh_expires_at: now + 86_400,
      revoked: true
    )

    client!("cid-empty", "Empty")

    client!("cid-nilscope", "NilScope")

    token!(
      client_id: "cid-nilscope",
      scope: nil,
      access_expires_at: now + 3600,
      refresh_expires_at: now + 86_400
    )

    conns = Console.connections() |> Map.new(&{&1.client_id, &1})

    revoked = conns["cid-revoked"]
    assert revoked.status == :revoked
    assert revoked.scopes == []
    assert revoked.active_tokens == 0
    assert revoked.next_access_expiry == nil

    empty = conns["cid-empty"]
    assert empty.status == :no_tokens
    assert empty.total_tokens == 0
    assert empty.last_issued == nil

    nilscope = conns["cid-nilscope"]
    assert nilscope.status == :active
    # a nil-scope token contributes no granted scopes
    assert nilscope.scopes == []
    assert hd(nilscope.tokens).scopes == []
  end

  # ── console: set_connection_scopes ──────────────────────────────────────────────

  test "set_connection_scopes intersects supported scopes and spares revoked tokens" do
    now = System.system_time(:second)
    client!("cid-scope", "Scoped")

    live =
      token!(
        client_id: "cid-scope",
        scope: "parqet:read",
        access_expires_at: now + 3600,
        refresh_expires_at: now + 86_400
      )

    dead =
      token!(
        client_id: "cid-scope",
        scope: "parqet:read",
        access_expires_at: now + 3600,
        revoked: true
      )

    # de-dups, sorts, and drops the unsupported "bogus:scope"
    assert {:ok, %{tokens_updated: 1, scopes: ["cron:read", "parqet:write"]}} =
             Console.set_connection_scopes("cid-scope", [
               "parqet:write",
               "bogus:scope",
               "parqet:write",
               "cron:read"
             ])

    assert AuthRepo.get(Token, live.id).scope == "cron:read parqet:write"
    # the revoked token keeps its old scope
    assert AuthRepo.get(Token, dead.id).scope == "parqet:read"
  end

  test "the approval executor atomically applies a connection scope change" do
    now = System.system_time(:second)
    client!("cid-scope-approved", "Approved")

    token =
      token!(
        client_id: "cid-scope-approved",
        scope: "time:read",
        access_expires_at: now + 3600,
        refresh_expires_at: now + 86_400
      )

    assert {:ok, %{tokens_updated: 1, scopes: ["email:send", "time:read"]}} =
             Mcp.Approvals.Executor.run("console.set_connection_scopes", %{
               "connection_id" => "cid-scope-approved",
               "previous_scopes" => ["time:read"],
               "scopes" => ["time:read", "email:send"]
             })

    assert AuthRepo.get(Token, token.id).scope == "email:send time:read"
  end

  test "the approval executor rejects stale connection scope changes without overwriting newer state" do
    now = System.system_time(:second)
    client!("cid-scope-stale", "Stale")

    token =
      token!(
        client_id: "cid-scope-stale",
        scope: "time:read",
        access_expires_at: now + 3600,
        refresh_expires_at: now + 86_400
      )

    stale_payload = %{
      "connection_id" => "cid-scope-stale",
      "previous_scopes" => ["time:read"],
      "scopes" => ["time:read", "email:send"]
    }

    assert {:ok, %{tokens_updated: 1, scopes: ["food:write"]}} =
             Console.set_connection_scopes("cid-scope-stale", ["food:write"])

    assert {:error, :drift} =
             Mcp.Approvals.Executor.run("console.set_connection_scopes", stale_payload)

    assert AuthRepo.get(Token, token.id).scope == "food:write"
  end

  test "the connection scope executor requires a staged previous scope precondition" do
    now = System.system_time(:second)
    client!("cid-scope-precondition", "Precondition")

    token =
      token!(
        client_id: "cid-scope-precondition",
        scope: "time:read",
        access_expires_at: now + 3600,
        refresh_expires_at: now + 86_400
      )

    assert {:error, :missing_precondition} =
             Mcp.Approvals.Executor.run("console.set_connection_scopes", %{
               "connection_id" => "cid-scope-precondition",
               "scopes" => ["time:read", "email:send"]
             })

    assert AuthRepo.get(Token, token.id).scope == "time:read"
  end

  # ── console: deletion counts ────────────────────────────────────────────────────

  defp authcode!(id, client_id) do
    {:ok, _} =
      AuthRepo.insert(%AuthCode{
        code: id,
        client_id: client_id,
        redirect_uri: "https://x/cb",
        code_challenge: "c",
        code_challenge_method: "S256",
        expires_at: 0
      })
  end

  test "delete_connection removes the client, its tokens and auth codes" do
    client!("cid-del")
    token!(client_id: "cid-del", scope: "x", access_expires_at: 0)
    authcode!("ac-del", "cid-del")

    assert %{clients: 1, tokens: 1, auth_codes: 1} = Console.delete_connection("cid-del")
    assert Console.connection("cid-del") == nil
  end

  test "delete_connections handles a selected set and a no-op empty list" do
    client!("cid-a")
    client!("cid-b")
    token!(client_id: "cid-a", scope: "x", access_expires_at: 0)
    token!(client_id: "cid-b", scope: "x", access_expires_at: 0)

    assert %{clients: 0, tokens: 0, auth_codes: 0} = Console.delete_connections([])
    assert %{clients: 1, tokens: 1} = Console.delete_connections(["cid-a"])
    assert Console.connection("cid-a") == nil
    refute Console.connection("cid-b") == nil
  end

  test "delete_all_connections clears every client, token and auth code" do
    client!("cid-x")
    client!("cid-y")
    token!(client_id: "cid-x", scope: "x", access_expires_at: 0)
    authcode!("ac-x", "cid-x")

    assert %{clients: 2, tokens: 1, auth_codes: 1} = Console.delete_all_connections()
    assert Console.connections() == []
  end

  # ── console: overview aggregates ────────────────────────────────────────────────

  test "overview counts oauth clients + service tokens and last-60m distinct callers" do
    now = System.system_time(:second)
    client!("cid-ov")

    AuthRepo.insert!(%Mcp.Auth.ServiceToken{
      name: "cron",
      token_hash: "svc-hash",
      scope: "parqet:read",
      revoked: false
    })

    # Two distinct callers inside the window (one oauth, one service token, the
    # oauth one twice) plus a stale caller outside it — only the two recent
    # distinct client_ids count toward the pulse.
    for {at, cid} <- [
          {now - 60, "cid-ov"},
          {now - 120, "service:cron"},
          {now - 120, "cid-ov"},
          {now - 7200, "cid-old"}
        ] do
      AuditRepo.insert!(%Entry{at: at, client_id: cid, tool: "parqet.status", status: "ok"})
    end

    o = Console.overview()
    assert o.client_count == 1
    assert o.service_token_count == 1
    assert o.active_60m_count == 2
  end

  # ── request_log: record/5 capture via the live writer ───────────────────────────

  defp flush_writer, do: :sys.get_state(RequestLog)

  defp frame(auth), do: %{assigns: %{mcp_auth: auth}}

  test "record/5 captures the connection, status and bodies from a reply frame" do
    f = frame(%{client_id: "cid-rec", scope: "parqet:read"})
    started = System.monotonic_time(:millisecond)

    assert RequestLog.record(
             "parqet.status",
             %{"q" => 1},
             f,
             started,
             {:reply, %{"ok" => true}, f}
           ) ==
             :ok

    flush_writer()

    [e] = RequestLog.recent(client_id: "cid-rec")
    assert e.tool == "parqet.status"
    assert e.scope == "parqet:read"
    assert e.status == "ok"
    assert is_integer(e.duration_ms)
    assert e.params_json =~ ~s("q":1)
    assert e.result_json =~ ~s("ok":true)
  end

  test "record/5 maps error / noreply / bare results and an auth-less frame" do
    f = frame(%{client_id: "cid-shapes", scope: "x"})
    now = System.monotonic_time(:millisecond)

    RequestLog.record("t.err", %{}, f, now, {:error, %{"why" => "no"}, f})
    RequestLog.record("t.noreply", %{}, f, now, {:noreply, f})
    RequestLog.record("t.bare", %{}, f, now, %{"bare" => 1})
    # a frame without mcp_auth → no client_id / scope captured
    RequestLog.record("t.noauth", %{}, %{assigns: %{}}, now, {:reply, %{}, %{}})
    flush_writer()

    byname = RequestLog.recent(limit: 50) |> Map.new(&{&1.tool, &1})
    assert byname["t.err"].status == "error"
    assert byname["t.noreply"].status == "noreply"
    assert byname["t.noreply"].result_json == nil
    assert byname["t.bare"].status == "ok"
    assert byname["t.noauth"].client_id == nil
    assert byname["t.noauth"].scope == nil
  end

  # ── request_log: distinct lists, get, count, filters ────────────────────────────

  defp entry!(attrs),
    do: AuditRepo.insert!(struct(%Entry{at: 0, tool: "x.y", status: "ok"}, attrs))

  test "clients/0 and tools_seen/0 return sorted distinct non-nil values" do
    entry!(%{client_id: "cb", tool: "b.tool"})
    entry!(%{client_id: "ca", tool: "a.tool"})
    entry!(%{client_id: nil, tool: "a.tool"})

    assert RequestLog.clients() == ["ca", "cb"]
    assert RequestLog.tools_seen() == ["a.tool", "b.tool"]
  end

  test "get/1, count/0 and filtering by client_id + blank query" do
    e = entry!(%{at: 10, client_id: "cid-f", tool: "p.q", status: "ok"})
    entry!(%{at: 20, client_id: "other", tool: "p.r", status: "error"})

    assert RequestLog.get(e.id).tool == "p.q"
    assert RequestLog.count() == 2
    assert [%{client_id: "cid-f"}] = RequestLog.recent(client_id: "cid-f")
    # a blank query is trimmed away → no filtering
    assert length(RequestLog.recent(query: "   ")) == 2
    assert length(RequestLog.recent(limit: 1)) == 1
  end
end
