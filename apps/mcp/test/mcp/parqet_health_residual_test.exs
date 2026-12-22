defmodule Mcp.ParqetHealthResidualTest do
  @moduledoc """
  Residual branches of the Parqet sync/oauth engine and the Withings API client.
  All network seams are injected (`:parqet_api_request`, `:parqet_oauth_poster`,
  `:withings_api_post`, `:health_oauth_poster`) — nothing touches the wire.
  """
  use ExUnit.Case, async: false

  alias Mcp.Repos.Parqet, as: ParqetRepo
  alias Mcp.Repos.Health, as: HealthRepo
  alias Mcp.Parqet
  alias Mcp.Parqet.{Oauth, Sync}
  alias Mcp.Health.Providers
  alias Mcp.Health.Withings.Client, as: Withings
  alias Mcp.Health.Withings.SourceIdentity, as: WithingsSourceIdentity

  setup do
    p = Ecto.Adapters.SQL.Sandbox.start_owner!(ParqetRepo, shared: true)
    a = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    h = Ecto.Adapters.SQL.Sandbox.start_owner!(HealthRepo, shared: true)
    Application.put_env(:mcp, :parqet_client_id, "test-client")
    Application.put_env(:mcp, :withings_client_id, "vc")
    Application.put_env(:mcp, :withings_client_secret, "vs")

    on_exit(fn ->
      for k <- [
            :parqet_client_id,
            :parqet_oauth_poster,
            :parqet_api_request,
            :withings_client_id,
            :withings_client_secret,
            :withings_api_post,
            :health_oauth_poster
          ],
          do: Application.delete_env(:mcp, k)

      Ecto.Adapters.SQL.Sandbox.stop_owner(p)
      Ecto.Adapters.SQL.Sandbox.stop_owner(a)
      Ecto.Adapters.SQL.Sandbox.stop_owner(h)
    end)

    :ok
  end

  # ── parqet helpers ──────────────────────────────────────────────────────────────

  defp seed_token(opts \\ []) do
    offset_ms = Keyword.get(opts, :expires_in_ms, 3_600_000)
    refresh = Keyword.get(opts, :refresh_token, "rt-1")

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(offset_ms, :millisecond)
      |> DateTime.truncate(:millisecond)
      |> DateTime.to_iso8601()

    iso = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

    ParqetRepo.query!(
      "INSERT INTO parqet_tokens (id, access_token, refresh_token, token_type, scope, expires_at, obtained_at, updated_at) VALUES (1, ?, ?, 'Bearer', 'portfolio:read portfolio:write', ?, ?, ?)",
      ["at-1", refresh, expires_at, iso, iso]
    )
  end

  defp stub_api(fun), do: Application.put_env(:mcp, :parqet_api_request, fun)
  defp stub_poster(fun), do: Application.put_env(:mcp, :parqet_oauth_poster, fun)

  # ── sync: ensure existing portfolio + real_estate/custom holdings ───────────────

  test "sync_portfolio reuses an existing Parqet portfolio and pushes real_estate + custom" do
    seed_token()
    pf = Parqet.create_portfolio("Estate", "EUR")
    Parqet.set_portfolio_parqet_id(pf["id"], "PQEXIST")

    re =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "real_estate",
        "name" => "Flat"
      })

    cu =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "custom",
        "name" => "Watch",
        "asset_product" => "material_asset"
      })

    stub_api(fn :post, url, _t, _b ->
      cond do
        String.ends_with?(url, "/holdings/real-estate") -> {:ok, 200, ~s({"id":"HRE"})}
        String.ends_with?(url, "/holdings/custom") -> {:ok, 200, ~s({"id":"HCU"})}
      end
    end)

    assert {:ok, r} = Sync.sync_portfolio(pf["id"])
    refute r.created_portfolio
    assert r.parqet_portfolio_id == "PQEXIST"
    assert r.holdings_ensured == 2
    assert r.errors == []
    assert Parqet.get_holding(re["id"])["parqet_holding_id"] == "HRE"
    assert Parqet.get_holding(cu["id"])["parqet_holding_id"] == "HCU"
  end

  # ── sync: per-holding + per-quote error surfacing ───────────────────────────────

  test "sync_portfolio surfaces a holding-create error and keeps going" do
    seed_token()
    pf = Parqet.create_portfolio("Y", "EUR")

    Parqet.create_holding(%{
      "portfolio_id" => pf["id"],
      "kind" => "cash",
      "name" => "Bank",
      "currency" => "EUR"
    })

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b -> {:ok, 200, ~s({"id":"PQN"})}
      :post, _url, _t, _b -> {:ok, 500, "nope"}
    end)

    assert {:ok, r} = Sync.sync_portfolio(pf["id"])
    assert r.errors != []
    assert hd(r.errors) =~ "holding Bank"
    assert r.quotes_pushed == 0
  end

  test "sync_portfolio surfaces a quote-push error" do
    seed_token()
    pf = Parqet.create_portfolio("Q", "EUR")

    cash =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "cash",
        "name" => "Bank",
        "currency" => "EUR"
      })

    Parqet.create_quote(%{
      "holding_id" => cash["id"],
      "datetime" => "2026-01-01",
      "price" => 50.0
    })

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b ->
        {:ok, 200, ~s({"id":"PQQ"})}

      :post, url, _t, _b ->
        cond do
          String.ends_with?(url, "/holdings/cash") -> {:ok, 200, ~s({"id":"HK"})}
          String.ends_with?(url, "/quotes/user-managed") -> {:ok, 500, "rejected"}
        end
    end)

    assert {:ok, r} = Sync.sync_portfolio(pf["id"])
    assert r.quotes_pushed == 0
    assert Enum.any?(r.errors, &(&1 =~ "quotes"))
  end

  # ── sync: to_api_activity asset-identifier mapping ──────────────────────────────

  test "activity payload maps crypto symbol, non-security holding, and bare→isin" do
    seed_token()
    pf = Parqet.create_portfolio("Mixed", "EUR")

    cash =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "cash",
        "name" => "Wallet",
        "currency" => "EUR"
      })

    Parqet.create_activity(%{
      "portfolio_id" => pf["id"],
      "type" => "buy",
      "datetime" => "2026-01-01T00:00:00Z",
      "shares" => 1,
      "price" => 1.0,
      "symbol" => "BTC"
    })

    Parqet.create_activity(%{
      "portfolio_id" => pf["id"],
      "type" => "deposit",
      "datetime" => "2026-01-02T00:00:00Z",
      "shares" => 1,
      "price" => 1.0,
      "holding_id" => cash["id"]
    })

    Parqet.create_activity(%{
      "portfolio_id" => pf["id"],
      "type" => "withdrawal",
      "datetime" => "2026-01-03T00:00:00Z",
      "shares" => 1,
      "price" => 1.0
    })

    test_pid = self()

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b ->
        {:ok, 200, ~s({"id":"PQM"})}

      :post, url, _t, body ->
        cond do
          String.ends_with?(url, "/holdings/cash") ->
            {:ok, 200, ~s({"id":"HK"})}

          String.ends_with?(url, "/activities") ->
            send(test_pid, {:activities, body["activities"]})
            {:ok, 200, ~s({"ok":true})}
        end
    end)

    assert {:ok, r} = Sync.sync_portfolio(pf["id"])
    assert r.activities_pushed == 3

    assert_received {:activities, acts}
    crypto = Enum.find(acts, &(&1["symbol"] == "BTC"))
    assert crypto["assetIdentifierType"] == "crypto_symbol"

    held = Enum.find(acts, &(&1["assetIdentifierType"] == "cash"))
    assert held["holding_id"] == "HK"

    bare = Enum.find(acts, &(&1["type"] == "withdrawal"))
    assert bare["assetIdentifierType"] == "isin"
    refute Map.has_key?(bare, "symbol")
  end

  # ── sync: net_worth local fallbacks ─────────────────────────────────────────────

  test "net_worth falls back locally and flags not_connected without a token" do
    Parqet.create_portfolio("Local", "EUR")

    assert {:ok, nw} = Sync.net_worth("EUR")
    assert nw.source == "local_fallback"
    assert nw.reason == "not_connected"
    assert is_map(nw.net_worth_by_currency)
  end

  test "net_worth flags an unexpected upstream payload as unexpected_response" do
    seed_token()
    Parqet.create_portfolio("Local2", "EUR")
    stub_api(fn _m, _u, _t, _b -> {:ok, 200, ~s({"not_items":true})} end)

    assert {:ok, nw} = Sync.net_worth("EUR")
    assert nw.source == "local_fallback"
    assert nw.reason == "unexpected_response"
  end

  # ── sync: remote_portfolio error from performance ───────────────────────────────

  test "remote_portfolio surfaces a performance error" do
    seed_token()

    stub_api(fn
      :get, url, _t, nil ->
        if String.ends_with?(url, "/holdings"),
          do: {:ok, 200, ~s({"items":[]})},
          else: {:ok, 200, ~s({"items":[{"id":"PQ1","name":"X","currency":"EUR"}]})}

      :post, _u, _t, _b ->
        {:ok, 500, "perf down"}
    end)

    assert {:error, msg} = Sync.remote_portfolio("PQ1", "EUR")
    assert msg =~ "500"
  end

  # ── oauth: exchange_code paths ──────────────────────────────────────────────────

  test "exchange_code rejects an unknown state" do
    assert Oauth.exchange_code("code", "bogus") == {:error, "Unknown or expired OAuth state"}
  end

  test "exchange_code stores tokens on success (string expires_in)" do
    url = Oauth.build_authorize_url()
    assert String.starts_with?(url, "https://connect.parqet.com/oauth2/authorize?")
    state = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")

    stub_poster(fn _u, params ->
      assert params["grant_type"] == "authorization_code"
      {:ok, 200, ~s({"access_token":"AT9","refresh_token":"rt9","expires_in":"3600"})}
    end)

    assert Oauth.exchange_code("code", state) == :ok
    assert Oauth.connected?()
    s = Oauth.connection_status()
    assert s.connected
    refute s.token_expired
  end

  # ── oauth: keep_alive / valid-token / status / clear ────────────────────────────

  test "keep_alive is a no-op when never connected" do
    assert Oauth.keep_alive() == {:skipped, "not connected"}
    assert Oauth.connection_status().keepalive.last_status == "skipped"
  end

  test "keep_alive skips when the stored token has no refresh_token" do
    seed_token(refresh_token: "")
    assert Oauth.keep_alive() == {:skipped, "no refresh_token"}
    assert Oauth.connection_status().keepalive.last_status == "skipped"
  end

  test "get_valid_access_token returns the stored token when still fresh" do
    seed_token()
    assert Oauth.get_valid_access_token() == "at-1"
  end

  test "get_valid_access_token is nil when never connected" do
    assert Oauth.get_valid_access_token() == nil
  end

  test "token_request surfaces a transport error and yields no token" do
    seed_token(expires_in_ms: -1000)
    stub_poster(fn _u, _p -> {:error, :timeout} end)
    assert Oauth.get_valid_access_token() == nil
    assert Oauth.connection_status().keepalive.last_status == "error"
  end

  test "connection_status without a token reports configured-but-disconnected" do
    s = Oauth.connection_status()
    refute s.connected
    assert s.client_configured
    # has_write_scope falls back to the configured default scope
    assert s.has_write_scope
    refute s.token_expired
    assert s.keepalive.consecutive_failures == 0
  end

  test "an expired access token with a live refresh token is NOT token_expired (auto-refreshes)" do
    seed_token(expires_in_ms: -1000, refresh_token: "rt-live")
    s = Oauth.connection_status()
    assert s.connected
    # the access token is past expiry but get_valid_access_token/0 refreshes it
    refute s.token_expired
  end

  test "an expired access token with no refresh token IS token_expired (needs reauth)" do
    seed_token(expires_in_ms: -1000, refresh_token: "")
    s = Oauth.connection_status()
    assert s.connected
    assert s.token_expired
  end

  test "clear_tokens disconnects" do
    seed_token()
    assert Oauth.connected?()
    assert Oauth.clear_tokens() == :ok
    refute Oauth.connected?()
  end

  # ── withings client helpers ─────────────────────────────────────────────────────

  defp connect_withings(opts \\ []) do
    offset = Keyword.get(opts, :expires_in_ms, 3_600_000)
    {:ok, connection_id} = WithingsSourceIdentity.from_oauth(%{"userid" => 10_129})

    {:ok, _} =
      Providers.save_authorization_tokens(:withings, %{
        access_token: "AT",
        refresh_token: "RT",
        expires_at: Providers.now_ms() + offset,
        scope: "user.metrics",
        connection_id: connection_id
      })
  end

  defp stub_withings(fun), do: Application.put_env(:mcp, :withings_api_post, fun)

  defp env(status, body), do: {:ok, 200, Jason.encode!(%{"status" => status, "body" => body})}

  # ── withings: pagination + reads ────────────────────────────────────────────────

  test "get_measures follows offset pagination and returns every group" do
    connect_withings()

    grp = fn id -> %{"grpid" => id, "date" => 1_780_000_000 + id, "measures" => []} end

    stub_withings(fn _url, form, _t ->
      if Map.has_key?(form, "offset"),
        do: env(0, %{"measuregrps" => [grp.(2)], "more" => 0}),
        else: env(0, %{"measuregrps" => [grp.(1)], "more" => 1, "offset" => 5})
    end)

    assert {:ok, grps} = Withings.get_measures(0, 100)
    assert length(grps) == 2
  end

  test "get_sleep_summaries returns the series list" do
    connect_withings()

    stub_withings(fn _url, _form, _t ->
      env(0, %{"series" => [%{"id" => 1, "date" => "2026-06-20"}], "more" => 0})
    end)

    assert {:ok, [%{"id" => 1}]} = Withings.get_sleep_summaries("2026-06-01", "2026-06-30")
  end

  # ── withings: refresh-on-601 + error shapes ─────────────────────────────────────

  test "post refreshes and retries once on a 601 status envelope" do
    connect_withings()
    ctr = :counters.new(1, [])

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200,
       Jason.encode!(%{
         "status" => 0,
         "body" => %{
           "userid" => 10_129,
           "access_token" => "AT2",
           "refresh_token" => "RT2",
           "expires_in" => 10_800
         }
       })}
    end)

    stub_withings(fn _url, _form, _t ->
      :counters.add(ctr, 1, 1)

      if :counters.get(ctr, 1) == 1,
        do: {:ok, 200, Jason.encode!(%{"status" => 601})},
        else: env(0, %{"measuregrps" => [], "more" => 0})
    end)

    assert {:ok, []} = Withings.get_measures(0, 100)
    assert Providers.load_tokens(:withings).access_token == "AT2"
  end

  test "post surfaces a non-zero, non-auth status with the error field" do
    connect_withings()
    stub_withings(fn _url, _form, _t -> env(100, %{}) |> with_error("nope") end)

    assert {:error, msg} = Withings.get_measures(0, 100)
    assert msg =~ "status=100"
    assert msg =~ "nope"
  end

  test "post surfaces malformed JSON, a non-200 HTTP status, and a transport error" do
    connect_withings()

    stub_withings(fn _url, _form, _t -> {:ok, 200, "<<not json"} end)
    assert {:error, m1} = Withings.get_measures(0, 100)
    assert m1 =~ "malformed JSON"

    stub_withings(fn _url, _form, _t -> {:ok, 500, "boom"} end)
    assert {:error, m2} = Withings.get_measures(0, 100)
    assert m2 =~ "HTTP 500"
    assert m2 =~ "boom"

    stub_withings(fn _url, _form, _t -> {:error, :timeout} end)
    assert {:error, m3} = Withings.get_measures(0, 100)
    assert m3 =~ "failed"
    assert m3 =~ "timeout"
  end

  # An error-bearing withings envelope (status != 0 with an "error" string).
  defp with_error({:ok, 200, json}, err) do
    decoded = Jason.decode!(json)
    {:ok, 200, Jason.encode!(Map.put(decoded, "error", err))}
  end

  # ── withings: token refresh branches ────────────────────────────────────────────

  test "get_measures fails clearly when Withings is not connected" do
    assert {:error, msg} = Withings.get_measures(0, 100)
    assert msg =~ "not connected"
  end

  test "a near-expiry token is refreshed before the call" do
    connect_withings(expires_in_ms: 30_000)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200,
       Jason.encode!(%{
         "status" => 0,
         "body" => %{
           "userid" => 10_129,
           "access_token" => "AT3",
           "refresh_token" => "RT3",
           "expires_in" => 10_800
         }
       })}
    end)

    stub_withings(fn _url, _form, _t -> env(0, %{"measuregrps" => [], "more" => 0}) end)

    assert {:ok, []} = Withings.get_measures(0, 100)
    assert Providers.load_tokens(:withings).access_token == "AT3"
  end

  test "a failed refresh surfaces a re-link message" do
    connect_withings(expires_in_ms: -1000)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200, Jason.encode!(%{"status" => 1})}
    end)

    assert {:error, msg} = Withings.get_measures(0, 100)
    assert msg =~ "refresh failed"
  end
end
