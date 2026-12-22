defmodule Mcp.ParqetConnectTest do
  @moduledoc """
  The Parqet Connect tier (outbound OAuth + API client + push/read sync). The
  token endpoint (`:parqet_oauth_poster`) and the API call (`:parqet_api_request`)
  are injected so nothing hits the network.
  """
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers

  alias Mcp.Repos.Parqet, as: Repo
  alias Mcp.Parqet
  alias Mcp.Parqet.{Oauth, Client, Sync}
  alias Mcp.Tools

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    Application.put_env(:mcp, :parqet_client_id, "test-client")

    on_exit(fn ->
      Application.delete_env(:mcp, :parqet_client_id)
      Application.delete_env(:mcp, :parqet_oauth_poster)
      Application.delete_env(:mcp, :parqet_api_request)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)

    :ok
  end

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp seed_token(opts \\ []) do
    offset_ms = Keyword.get(opts, :expires_in_ms, 3_600_000)
    refresh = Keyword.get(opts, :refresh_token, "rt-1")

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(offset_ms, :millisecond)
      |> DateTime.truncate(:millisecond)
      |> DateTime.to_iso8601()

    iso = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

    Repo.query!(
      "INSERT INTO parqet_tokens (id, access_token, refresh_token, token_type, scope, expires_at, obtained_at, updated_at) VALUES (1, ?, ?, 'Bearer', 'portfolio:read portfolio:write', ?, ?, ?)",
      ["at-1", refresh, expires_at, iso, iso]
    )
  end

  defp stub_api(fun), do: Application.put_env(:mcp, :parqet_api_request, fun)

  # ── connect-key (owner gate) ──────────────────────────────────────────────────

  test "connect-key round-trips and rejects tampering / wrong context" do
    key = Oauth.sign_connect_key()
    assert Oauth.verify_connect_key(key) == :ok
    assert Oauth.verify_connect_key(key <> "x") == :error
    assert Oauth.verify_connect_key("garbage") == :error
    assert Oauth.verify_connect_key(nil) == :error
  end

  test "connect_url embeds a valid key; configured? reflects client_id" do
    assert Oauth.configured?()
    url = Oauth.connect_url()
    assert url =~ "/oauth/parqet/start?k="
    "k=" <> key = url |> String.split("?") |> List.last()
    assert Oauth.verify_connect_key(key) == :ok

    Application.delete_env(:mcp, :parqet_client_id)
    refute Oauth.configured?()
  end

  test "the connect_url tool mints a link only for a first-time connection" do
    assert {:ok, %{"url" => url}} = call_tool(Tools.ParqetConnectUrl, %{})
    assert url =~ "/oauth/parqet/start?k="
  end

  test "the connect_url tool refuses when Parqet is already connected" do
    seed_token()

    assert {:error, msg} = call_tool(Tools.ParqetConnectUrl, %{})
    assert msg =~ "already connected"
    assert msg =~ "Console"
  end

  test "the connect_url tool requires parqet:write (connecting enables writes)" do
    assert Tools.ParqetConnectUrl.scopes() == ["parqet:write"]
    assert Tools.ParqetConnectUrl.__scopes__() == ["parqet:write"]
  end

  # ── authorize URL (PKCE) ──────────────────────────────────────────────────────

  test "build_authorize_url persists a single-use state+verifier and carries PKCE params" do
    url = Oauth.build_authorize_url()
    q = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert q["client_id"] == "test-client"
    assert q["code_challenge_method"] == "S256"
    assert q["response_type"] == "code"
    assert q["redirect_uri"] =~ "/oauth/parqet/callback"
    assert byte_size(q["code_challenge"]) > 20

    %{rows: [[verifier]]} =
      Repo.query!("SELECT code_verifier FROM parqet_oauth_state WHERE state = ?", [q["state"]])

    # challenge MUST be S256(verifier)
    expected = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    assert q["code_challenge"] == expected
  end

  # ── token exchange / refresh ───────────────────────────────────────────────────

  test "exchange_code stores tokens and consumes the state (single-use)" do
    assert {:skipped, "not connected"} = Oauth.keep_alive()
    assert Oauth.connection_status().keepalive.last_status == "skipped"

    url = Oauth.build_authorize_url()
    state = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")

    Application.put_env(:mcp, :parqet_oauth_poster, fn _url, params ->
      assert params["grant_type"] == "authorization_code"
      assert params["code_verifier"] != nil

      {:ok, 200,
       ~s({"access_token":"AT","refresh_token":"RT","expires_in":3600,"scope":"portfolio:read"})}
    end)

    assert Oauth.exchange_code("the-code", state) == :ok
    assert Oauth.connected?()
    assert Oauth.get_valid_access_token() == "AT"
    assert Oauth.connection_status().keepalive.last_status == nil

    # state is single-use — a replay fails
    assert {:error, _} = Oauth.exchange_code("the-code", state)
  end

  test "exchange_code refuses to overwrite an existing binding" do
    seed_token()
    url = Oauth.build_authorize_url()
    state = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")

    assert {:error, msg} = Oauth.exchange_code("the-code", state)
    assert msg =~ "already connected"
    # the stored token is untouched
    assert Oauth.get_valid_access_token() == "at-1"
  end

  test "disconnect waits for an in-flight exchange and remains final" do
    owner = self()
    supervisor = start_supervised!({Task.Supervisor, []})
    url = Oauth.build_authorize_url()
    state = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")

    Application.put_env(:mcp, :parqet_oauth_poster, fn _url, params ->
      assert params["grant_type"] == "authorization_code"
      send(owner, {:exchange_started, self()})

      receive do
        :finish_exchange ->
          {:ok, 200, ~s({"access_token":"FRESH-AT","refresh_token":"FRESH-RT","expires_in":3600})}
      end
    end)

    exchange =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Oauth.exchange_code("the-code", state)
      end)

    assert_receive {:exchange_started, exchange_pid}

    disconnect =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(owner, :disconnect_started)
        result = Oauth.clear_tokens()
        send(owner, {:disconnect_finished, result})
        result
      end)

    assert_receive :disconnect_started
    refute_receive {:disconnect_finished, _result}, 100

    send(exchange_pid, :finish_exchange)
    assert Task.await(exchange) == :ok
    assert Task.await(disconnect) == :ok
    assert_received {:disconnect_finished, :ok}
    refute Oauth.connected?()
  end

  test "get_valid_access_token refreshes within the expiry skew and persists the new token" do
    seed_token(expires_in_ms: -1000, refresh_token: "rt-old")

    Application.put_env(:mcp, :parqet_oauth_poster, fn _url, params ->
      assert params["grant_type"] == "refresh_token"
      assert params["refresh_token"] == "rt-old"
      {:ok, 200, ~s({"access_token":"AT2","refresh_token":"rt-new","expires_in":3600})}
    end)

    assert Oauth.get_valid_access_token() == "AT2"
    # the rotated refresh token is stored; a fresh (unexpired) token is returned as-is
    assert Oauth.get_valid_access_token() == "AT2"
  end

  test "a stale refresh response cannot overwrite a newer token set" do
    seed_token(expires_in_ms: -1000, refresh_token: "rt-old")

    Application.put_env(:mcp, :parqet_oauth_poster, fn _url, params ->
      assert params["refresh_token"] == "rt-old"

      Repo.query!(
        "UPDATE parqet_tokens SET access_token = ?, refresh_token = ? WHERE id = 1",
        ["FRESH-AT", "fresh-rt"]
      )

      {:ok, 200, ~s({"access_token":"STALE-AT","refresh_token":"stale-rt","expires_in":3600})}
    end)

    assert Oauth.get_valid_access_token() == "FRESH-AT"

    assert %{rows: [["FRESH-AT", "fresh-rt"]]} =
             Repo.query!(
               "SELECT access_token, refresh_token FROM parqet_tokens WHERE id = 1",
               []
             )
  end

  test "a stale rejected refresh cannot mark a newer token set unhealthy" do
    seed_token(expires_in_ms: -1000, refresh_token: "rt-old")

    Application.put_env(:mcp, :parqet_oauth_poster, fn _url, _params ->
      Repo.query!(
        "UPDATE parqet_tokens SET access_token = ?, refresh_token = ? WHERE id = 1",
        ["FRESH-AT", "fresh-rt"]
      )

      {:ok, 400, "rejected old token"}
    end)

    assert Oauth.get_valid_access_token() == "FRESH-AT"
    assert Oauth.connection_status().keepalive.last_status == nil
  end

  test "disconnect waits for an in-flight refresh and cannot be resurrected" do
    owner = self()
    supervisor = start_supervised!({Task.Supervisor, []})
    seed_token(expires_in_ms: -1000, refresh_token: "rt-old")

    Application.put_env(:mcp, :parqet_oauth_poster, fn _url, params ->
      assert params["refresh_token"] == "rt-old"
      send(owner, {:refresh_started, self()})

      receive do
        :finish_refresh ->
          {:ok, 200,
           ~s({"access_token":"ROTATED-AT","refresh_token":"rotated-rt","expires_in":3600})}
      end
    end)

    refresh =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Oauth.get_valid_access_token()
      end)

    assert_receive {:refresh_started, refresh_pid}

    disconnect =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(owner, :disconnect_started)
        result = Oauth.clear_tokens()
        send(owner, {:disconnect_finished, result})
        result
      end)

    assert_receive :disconnect_started
    refute_receive {:disconnect_finished, _result}, 100

    send(refresh_pid, :finish_refresh)
    assert Task.await(refresh) == "ROTATED-AT"
    assert Task.await(disconnect) == :ok
    assert_received {:disconnect_finished, :ok}
    refute Oauth.connected?()
  end

  test "keep_alive is a no-op when never connected and records skipped health" do
    assert {:skipped, "not connected"} = Oauth.keep_alive()
    status = Oauth.connection_status()
    refute status.connected
    assert status.keepalive.last_status == "skipped"
  end

  # ── client ─────────────────────────────────────────────────────────────────────

  test "client returns :not_connected without a token, parses JSON with one" do
    assert Client.list_portfolios() == {:error, :not_connected}

    seed_token()

    stub_api(fn :get, url, "at-1", nil ->
      assert String.ends_with?(url, "/portfolios")
      {:ok, 200, ~s({"items":[{"id":"PQ1","name":"Brokerage"}]})}
    end)

    assert {:ok, %{"items" => [%{"id" => "PQ1"}]}} = Client.list_portfolios()
  end

  test "client maps 401 to :not_connected" do
    seed_token()
    stub_api(fn _m, _u, _t, _b -> {:ok, 401, "nope"} end)
    assert Client.list_portfolios() == {:error, :not_connected}
  end

  # ── shape_remote_portfolio (pure) ──────────────────────────────────────────────

  test "shape_remote_portfolio merges valuation + composition and drops sold holdings" do
    meta = %{
      "id" => "PQ1",
      "name" => "Portfolio B",
      "currency" => "EUR",
      "distinctBrokers" => ["x"]
    }

    perf = %{
      "netAllocations" => %{"net" => 1234.5},
      "holdings" => [
        %{
          "id" => "h1",
          "nickname" => "Gold",
          "asset" => %{"type" => "commodity"},
          "position" => %{"shares" => 2, "currentValue" => 1000},
          "quote" => %{"currency" => "EUR"}
        },
        %{
          "id" => "h2",
          "asset" => %{"type" => "security", "isin" => "DE1"},
          "position" => %{"shares" => 0, "currentValue" => 0}
        }
      ]
    }

    remote = [
      %{
        "id" => "h1",
        "asset" => %{"unit" => "g", "amount" => 100, "purity" => 999.9},
        "activityCount" => 3
      }
    ]

    shaped = Sync.shape_remote_portfolio(meta, perf, remote, true, "EUR")

    assert shaped.parqet_portfolio_id == "PQ1"
    assert shaped.net_value == 1234.5
    assert shaped.managed_here == true
    # the zero-share security is dropped; the gold holding keeps its composition extras
    assert [%{name: "Gold", unit: "g", amount: 100, purity: 999.9, activity_count: 3}] =
             shaped.holdings
  end

  # ── sync_portfolio (push) ──────────────────────────────────────────────────────

  test "sync_portfolio creates the Parqet portfolio, pushes activities, and is idempotent" do
    seed_token()
    pf = Parqet.create_portfolio("Brokerage", "EUR")

    Parqet.create_activity(%{
      "portfolio_id" => pf["id"],
      "type" => "buy",
      "datetime" => "2026-01-02T10:00:00Z",
      "shares" => 10,
      "price" => 100.0,
      "isin" => "DE0007164600"
    })

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, %{} = _b ->
        {:ok, 200, ~s({"id":"PQNEW"})}

      :post, url, _t, body ->
        assert String.ends_with?(url, "/portfolios/PQNEW/activities")
        assert length(body["activities"]) == 1
        assert hd(body["activities"])["assetIdentifierType"] == "isin"
        {:ok, 200, ~s({"ok":true})}
    end)

    assert {:ok, r1} = Sync.sync_portfolio(pf["id"])
    assert r1.created_portfolio
    assert r1.parqet_portfolio_id == "PQNEW"
    assert r1.activities_pushed == 1
    assert r1.errors == []
    assert Parqet.get_portfolio(pf["id"])["parqet_portfolio_id"] == "PQNEW"

    # second run: nothing new to push, portfolio already exists
    assert {:ok, r2} = Sync.sync_portfolio(pf["id"])
    refute r2.created_portfolio
    assert r2.activities_pushed == 0
  end

  # ── net_worth (read + fallback) ────────────────────────────────────────────────

  test "net_worth aggregates live Parqet valuations across all account portfolios" do
    seed_token()

    stub_api(fn
      :get, url, _t, nil ->
        assert String.ends_with?(url, "/portfolios")

        {:ok, 200,
         ~s({"items":[{"id":"PQ1","name":"Portfolio A","currency":"EUR"},{"id":"PQ2","name":"Portfolio B","currency":"EUR"}]})}

      :post, url, _t, body ->
        assert String.ends_with?(url, "/performance")
        [id] = body["portfolioIds"]
        net = if id == "PQ1", do: 1000, else: 500
        {:ok, 200, ~s({"netAllocations":{"net":#{net}},"holdings":[]})}
    end)

    assert {:ok, nw} = Sync.net_worth("EUR")
    assert nw.source == "parqet_performance"
    assert nw.grand_total == 1500
    assert length(nw.portfolios) == 2
  end

  test "net_worth falls back to the local store when Parqet is not connected" do
    # a local portfolio with a holding so the fallback has something to report
    pf = Parqet.create_portfolio("Local", "EUR")

    h =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "real_estate",
        "name" => "Flat"
      })

    Parqet.create_quote(%{
      "holding_id" => h["id"],
      "datetime" => "2026-01-01",
      "price" => 250_000.0
    })

    assert {:ok, nw} = Sync.net_worth("EUR")
    assert nw.source == "local_fallback"
    assert nw.reason == "not_connected"
    assert nw.net_worth_by_currency["EUR"] == 250_000.0
  end
end
