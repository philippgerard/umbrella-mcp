defmodule Mcp.ParqetSyncTest do
  @moduledoc """
  Outbound Parqet Connect layer (client request/response handling + sync push/read
  + outbound OAuth keep-alive). The HTTP call (`:parqet_api_request`) and the token
  endpoint (`:parqet_oauth_poster`) are injected so nothing touches the network.
  """
  use ExUnit.Case, async: false

  alias Mcp.Repos.Parqet, as: Repo
  alias Mcp.Parqet
  alias Mcp.Parqet.{Client, Oauth, RentSyncWorker, Sync}

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    auth = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    Application.put_env(:mcp, :parqet_client_id, "test-client")

    on_exit(fn ->
      Application.delete_env(:mcp, :parqet_client_id)
      Application.delete_env(:mcp, :parqet_oauth_poster)
      Application.delete_env(:mcp, :parqet_api_request)
      Application.delete_env(:mcp, :parqet_rent_materializer)
      Application.delete_env(:mcp, :parqet_rent_syncer)
      Application.delete_env(:mcp, :sync_failures_record)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(auth)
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
  defp stub_poster(fun), do: Application.put_env(:mcp, :parqet_oauth_poster, fun)

  defp activity(pf_id) do
    Parqet.create_activity(%{
      "portfolio_id" => pf_id,
      "type" => "buy",
      "datetime" => "2026-01-02T10:00:00Z",
      "shares" => 1,
      "price" => 10.0,
      "isin" => "DE0007164600"
    })
  end

  # ── client: status / decode mapping ─────────────────────────────────────────────

  test "request maps 204, empty, non-JSON, non-2xx, transport, and 403 outcomes" do
    seed_token()

    stub_api(fn _m, _u, _t, _b -> {:ok, 204, ""} end)
    assert Client.list_portfolios() == {:ok, nil}

    stub_api(fn _m, _u, _t, _b -> {:ok, 200, ""} end)
    assert Client.list_portfolios() == {:ok, nil}

    stub_api(fn _m, _u, _t, _b -> {:ok, 200, "<<not json"} end)
    assert {:error, j} = Client.list_portfolios()
    assert j =~ "non-JSON"

    stub_api(fn _m, _u, _t, _b -> {:ok, 500, "boom"} end)
    assert {:error, s} = Client.list_portfolios()
    assert s =~ "500"
    assert s =~ "boom"

    stub_api(fn _m, _u, _t, _b -> {:error, :timeout} end)
    assert {:error, t} = Client.list_portfolios()
    assert t =~ "failed"
    assert t =~ "timeout"

    stub_api(fn _m, _u, _t, _b -> {:ok, 403, "no"} end)
    assert Client.list_portfolios() == {:error, :not_connected}
  end

  test "get_permissions returns the list, [] when absent, and surfaces errors" do
    seed_token()

    stub_api(fn :get, url, _t, nil ->
      assert String.ends_with?(url, "/user")
      {:ok, 200, ~s({"permissions":[{"a":1}]})}
    end)

    assert {:ok, [%{"a" => 1}]} = Client.get_permissions()

    stub_api(fn :get, _u, _t, nil -> {:ok, 200, ~s({"other":true})} end)
    assert Client.get_permissions() == {:ok, []}

    stub_api(fn :get, _u, _t, nil -> {:ok, 500, "x"} end)
    assert {:error, _} = Client.get_permissions()
  end

  # ── client: endpoint wrappers ───────────────────────────────────────────────────

  test "get_performance posts portfolioIds + currency + interval" do
    seed_token()

    stub_api(fn :post, url, "at-1", body ->
      assert String.ends_with?(url, "/performance")
      assert body["portfolioIds"] == ["PQ1"]
      assert body["currency"] == "USD"
      assert body["interval"] == %{"type" => "relative", "value" => "7d"}
      {:ok, 200, ~s({"netAllocations":{"net":42}})}
    end)

    assert {:ok, %{"netAllocations" => %{"net" => 42}}} =
             Client.get_performance(["PQ1"],
               currency: "USD",
               interval: %{"type" => "relative", "value" => "7d"}
             )
  end

  test "get_performance defaults to EUR and a 1d relative interval" do
    seed_token()

    stub_api(fn :post, _u, _t, body ->
      assert body["currency"] == "EUR"
      assert body["interval"] == %{"type" => "relative", "value" => "1d"}
      {:ok, 200, ~s({"netAllocations":{"net":1}})}
    end)

    assert {:ok, _} = Client.get_performance(["PQ1"])
  end

  test "create_portfolio extracts the new id" do
    seed_token()

    stub_api(fn :post, url, _t, %{"name" => "X"} ->
      assert String.ends_with?(url, "/portfolios")
      {:ok, 200, ~s({"id":"PQX"})}
    end)

    assert Client.create_portfolio("X") == {:ok, "PQX"}
  end

  test "create_portfolio errors when no id comes back" do
    seed_token()
    stub_api(fn :post, _u, _t, _b -> {:ok, 200, ~s({"nope":1})} end)
    assert {:error, msg} = Client.create_portfolio("X")
    assert msg =~ "no id"
  end

  test "holding wrappers extract the id (any alias) or surface an error" do
    seed_token()

    stub_api(fn :post, _u, _t, _b -> {:ok, 200, ~s({"id":"H1"})} end)
    assert Client.create_real_estate_holding("P", %{}) == {:ok, "H1"}

    stub_api(fn :post, _u, _t, _b -> {:ok, 200, ~s({"holdingId":"H2"})} end)
    assert Client.create_commodity_holding("P", %{}) == {:ok, "H2"}

    stub_api(fn :post, _u, _t, _b -> {:ok, 200, ~s({"holding_id":"H3"})} end)
    assert Client.create_custom_holding("P", %{}) == {:ok, "H3"}

    stub_api(fn :post, _u, _t, _b -> {:ok, 200, ~s({"x":1})} end)
    assert {:error, m} = Client.create_cash_holding("P", %{})
    assert m =~ "no id"

    stub_api(fn _m, _u, _t, _b -> {:ok, 500, "boom"} end)
    assert {:error, e} = Client.create_commodity_holding("P", %{})
    assert e =~ "500"
  end

  test "create_activities posts the activity array and decodes the response" do
    seed_token()

    stub_api(fn :post, url, _t, body ->
      assert String.ends_with?(url, "/portfolios/P/activities")
      assert body == %{"activities" => [%{"type" => "buy"}]}
      {:ok, 200, ~s({"ok":true})}
    end)

    assert {:ok, %{"ok" => true}} = Client.create_activities("P", [%{"type" => "buy"}])
  end

  test "create_user_managed_quotes wraps the holding identifier" do
    seed_token()

    stub_api(fn :post, url, _t, body ->
      assert String.ends_with?(url, "/portfolios/P/quotes/user-managed")
      assert body["identifier"] == %{"type" => "holdingId", "value" => "H1"}
      assert body["quotes"] == [%{"price" => 1}]
      {:ok, 200, ~s({"ok":true})}
    end)

    assert {:ok, %{"ok" => true}} =
             Client.create_user_managed_quotes("P", "H1", [%{"price" => 1}])
  end

  # ── sync: net_worth ─────────────────────────────────────────────────────────────

  test "net_worth with include_holdings=false reports a holding_count" do
    seed_token()

    stub_api(fn
      :get, url, _t, nil ->
        assert String.ends_with?(url, "/portfolios")
        {:ok, 200, ~s({"items":[{"id":"PQ1","name":"Portfolio A","currency":"EUR"}]})}

      :post, _u, _t, _b ->
        {:ok, 200,
         ~s({"netAllocations":{"net":900},"holdings":[{"id":"h1","asset":{"type":"security"},"position":{"shares":3,"currentValue":900},"quote":{"currency":"EUR"}}]})}
    end)

    assert {:ok, nw} = Sync.net_worth("EUR", false)
    [p] = nw.portfolios
    assert p.holding_count == 1
    refute Map.has_key?(p, :holdings)
    assert p.net_value == 900
    assert nw.grand_total == 900
  end

  test "net_worth tolerates a per-portfolio performance error" do
    seed_token()

    stub_api(fn
      :get, _u, _t, nil ->
        {:ok, 200,
         ~s({"items":[{"id":"PQ1","name":"A","currency":"EUR"},{"id":"PQ2","name":"B","currency":"EUR"}]})}

      :post, _u, _t, body ->
        [id] = body["portfolioIds"]

        if id == "PQ1",
          do: {:ok, 200, ~s({"netAllocations":{"net":1000},"holdings":[]})},
          else: {:ok, 500, "down"}
    end)

    assert {:ok, nw} = Sync.net_worth("EUR")
    assert nw.grand_total == 1000
    ok = Enum.find(nw.portfolios, &(&1.parqet_portfolio_id == "PQ1"))
    bad = Enum.find(nw.portfolios, &(&1.parqet_portfolio_id == "PQ2"))
    assert ok.net_value == 1000
    assert bad.net_value == nil
    assert bad.error =~ "500"
  end

  test "net_worth falls back locally on an unexpected upstream error" do
    seed_token()
    Parqet.create_portfolio("Local", "EUR")
    stub_api(fn _m, _u, _t, _b -> {:ok, 500, "upstream"} end)

    assert {:ok, nw} = Sync.net_worth("EUR")
    assert nw.source == "local_fallback"
    assert nw.reason =~ "error:"
  end

  # ── sync: remote_portfolio ──────────────────────────────────────────────────────

  test "remote_portfolio merges valuation + composition for a managed portfolio" do
    seed_token()
    pf = Parqet.create_portfolio("Mirror", "EUR")
    Parqet.set_portfolio_parqet_id(pf["id"], "PQ1")

    stub_api(fn
      :get, url, _t, nil ->
        cond do
          String.ends_with?(url, "/portfolios/PQ1/holdings") ->
            {:ok, 200,
             ~s({"items":[{"id":"h1","asset":{"unit":"g","amount":10,"purity":999.9},"activityCount":2}]})}

          String.ends_with?(url, "/portfolios") ->
            {:ok, 200,
             ~s({"items":[{"id":"PQ1","name":"Mirror","currency":"EUR","distinctBrokers":["tr"]}]})}
        end

      :post, _u, _t, _b ->
        {:ok, 200,
         ~s({"netAllocations":{"net":555},"holdings":[{"id":"h1","nickname":"Gold","asset":{"type":"commodity"},"position":{"shares":2,"currentValue":500},"quote":{"currency":"EUR"}}]})}
    end)

    assert {:ok, r} = Sync.remote_portfolio("PQ1", "EUR")
    assert r.source == "parqet_performance"
    assert r.parqet_portfolio_id == "PQ1"
    assert r.net_value == 555
    assert r.managed_here == true
    assert [%{name: "Gold", unit: "g", amount: 10, activity_count: 2}] = r.holdings
  end

  test "remote_portfolio errors on an unknown Parqet id" do
    seed_token()

    stub_api(fn
      :get, url, _t, nil ->
        if String.ends_with?(url, "/holdings"),
          do: {:ok, 200, ~s({"items":[]})},
          else: {:ok, 200, ~s({"items":[{"id":"PQ9","name":"X","currency":"EUR"}]})}

      :post, _u, _t, _b ->
        {:ok, 200, ~s({"netAllocations":{"net":1},"holdings":[]})}
    end)

    assert {:error, msg} = Sync.remote_portfolio("PQ1", "EUR")
    assert msg =~ "Unknown Parqet portfolio"
  end

  test "remote_portfolio surfaces :not_connected without a token" do
    assert Sync.remote_portfolio("PQ1", "EUR") == {:error, :not_connected}
  end

  # ── sync: push (sync_portfolio / rebuild_portfolio) ─────────────────────────────

  test "sync_portfolio rejects an unknown portfolio" do
    assert {:error, msg} = Sync.sync_portfolio("nope")
    assert msg =~ "Unknown portfolio"
  end

  test "sync_portfolio reports not-connected when there is no token" do
    pf = Parqet.create_portfolio("X", "EUR")
    assert {:error, msg} = Sync.sync_portfolio(pf["id"])
    assert msg =~ "not connected"
  end

  test "sync_portfolio pushes holdings + activities + quotes and skips commodity quotes" do
    seed_token()
    pf = Parqet.create_portfolio("Assets", "EUR")

    commodity =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "commodity",
        "name" => "Gold",
        "metal" => "gold"
      })

    cash =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "cash",
        "name" => "Bank",
        "currency" => "EUR"
      })

    Parqet.create_quote(%{
      "holding_id" => commodity["id"],
      "datetime" => "2026-01-01",
      "price" => 1900.0
    })

    Parqet.create_quote(%{
      "holding_id" => cash["id"],
      "datetime" => "2026-01-01",
      "price" => 5000.0
    })

    activity(pf["id"])

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b ->
        {:ok, 200, ~s({"id":"PQNEW"})}

      :post, url, _t, _b ->
        cond do
          String.ends_with?(url, "/holdings/commodity") -> {:ok, 200, ~s({"id":"HC"})}
          String.ends_with?(url, "/holdings/cash") -> {:ok, 200, ~s({"id":"HK"})}
          String.ends_with?(url, "/activities") -> {:ok, 200, ~s({"ok":true})}
          String.ends_with?(url, "/quotes/user-managed") -> {:ok, 200, ~s({"ok":true})}
        end
    end)

    assert {:ok, r} = Sync.sync_portfolio(pf["id"])
    assert r.created_portfolio
    assert r.parqet_portfolio_id == "PQNEW"
    assert r.holdings_ensured == 2
    assert r.activities_pushed == 1
    assert r.quotes_pushed == 1
    assert r.errors == []

    assert Parqet.get_portfolio(pf["id"])["parqet_portfolio_id"] == "PQNEW"
    assert Parqet.get_holding(commodity["id"])["parqet_holding_id"] == "HC"
    assert Parqet.get_holding(cash["id"])["parqet_holding_id"] == "HK"
    assert Parqet.unpushed_activities(pf["id"]) == []
    assert Parqet.unpushed_quotes(cash["id"]) == []
    assert length(Parqet.unpushed_quotes(commodity["id"])) == 1

    log = Parqet.recent_sync_log(pf["id"]) |> hd()
    assert log["operation"] == "sync"
    assert log["status"] == "ok"
  end

  test "sync_portfolio records an error when an upstream push fails" do
    seed_token()
    pf = Parqet.create_portfolio("Y", "EUR")
    activity(pf["id"])

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b ->
        {:ok, 200, ~s({"id":"PQE"})}

      :post, url, _t, _b ->
        assert String.ends_with?(url, "/activities")
        {:ok, 500, "rejected"}
    end)

    assert {:ok, r} = Sync.sync_portfolio(pf["id"])
    assert r.activities_pushed == 0
    assert r.errors != []
    assert hd(r.errors) =~ "activities"
    assert Parqet.unpushed_activities(pf["id"]) != []

    log = Parqet.recent_sync_log(pf["id"]) |> hd()
    assert log["status"] == "error"
  end

  test "rebuild_portfolio creates a fresh view and supersedes the old one" do
    seed_token()
    pf = Parqet.create_portfolio("Z", "EUR")
    act = activity(pf["id"])
    Parqet.set_portfolio_parqet_id(pf["id"], "OLD")
    Parqet.record_parqet_view(pf["id"], "OLD")
    Parqet.mark_activity_pushed(act["id"])

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b ->
        {:ok, 200, ~s({"id":"NEW"})}

      :post, url, _t, _b ->
        assert String.ends_with?(url, "/activities")
        {:ok, 200, ~s({"ok":true})}
    end)

    assert {:ok, r} = Sync.rebuild_portfolio(pf["id"], "Z2")
    assert r.old_parqet_portfolio_id == "OLD"
    assert r.parqet_portfolio_id == "NEW"
    assert r.manual_step =~ "OLD"
    assert r.activities_pushed == 1

    assert Parqet.get_portfolio(pf["id"])["parqet_portfolio_id"] == "NEW"
    assert Parqet.get_portfolio(pf["id"])["name"] == "Z2"

    stale = Parqet.list_stale_parqet_views()

    assert Enum.any?(
             stale,
             &(&1["parqet_portfolio_id"] == "OLD" and &1["status"] == "superseded")
           )

    logs = Parqet.recent_sync_log(pf["id"])
    assert Enum.any?(logs, &(&1["operation"] == "rebuild" and &1["status"] == "ok"))
  end

  test "rebuild_portfolio notes when there was no previous Parqet portfolio" do
    seed_token()
    pf = Parqet.create_portfolio("Fresh", "EUR")
    activity(pf["id"])

    stub_api(fn
      :post, "https://connect.parqet.com/portfolios", _t, _b -> {:ok, 200, ~s({"id":"NEW"})}
      :post, _u, _t, _b -> {:ok, 200, ~s({"ok":true})}
    end)

    assert {:ok, r} = Sync.rebuild_portfolio(pf["id"])
    assert r.old_parqet_portfolio_id == nil
    assert r.manual_step =~ "No previous"
  end

  test "rebuild_portfolio rejects an unknown portfolio" do
    assert {:error, msg} = Sync.rebuild_portfolio("ghost")
    assert msg =~ "Unknown portfolio"
  end

  # ── oauth: keep-alive / refresh ─────────────────────────────────────────────────

  test "keep_alive refreshes and records ok health" do
    seed_token()

    stub_poster(fn _u, params ->
      assert params["grant_type"] == "refresh_token"
      {:ok, 200, ~s({"access_token":"AT3","refresh_token":"rt-2","expires_in":3600})}
    end)

    assert Oauth.keep_alive() == :ok
    s = Oauth.connection_status()
    assert s.keepalive.last_status == "ok"
    assert s.keepalive.last_refresh_at != nil
    assert s.keepalive.consecutive_failures == 0
  end

  test "keep_alive records an error when the refresh is rejected" do
    seed_token()
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    stub_poster(fn _u, _p -> {:ok, 400, "private-account-payload"} end)

    assert {:error, msg} = Oauth.keep_alive()
    assert msg =~ "400"
    refute msg =~ "private-account-payload"
    s = Oauth.connection_status()
    assert s.keepalive.last_status == "error"
    assert s.keepalive.last_detail == "Parqet token endpoint returned HTTP 400"
    assert s.keepalive.consecutive_failures == 1
    refute inspect(s.keepalive) =~ "private-account-payload"

    assert_receive {:sync_failure, failure}
    assert failure.mcp == "parqet"
    assert failure.source_id == "parqet"
    assert failure.resource == "token_keepalive"
    assert failure.outcome == "failed"
    assert [%{kind: "http_error", http_status: 400, retryable: false}] = failure.errors
    refute inspect(failure) =~ "private-account-payload"
  end

  test "keep_alive records a bounded crash diagnostic and re-raises" do
    seed_token()
    test_pid = self()
    raw_exception_text = "private token endpoint body owner@example.com token=SECRET"

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    stub_poster(fn _u, _p -> raise raw_exception_text end)

    assert_raise RuntimeError, raw_exception_text, fn -> Oauth.keep_alive() end

    assert_receive {:sync_failure, failure}
    assert failure.resource == "token_keepalive"
    assert failure.outcome == "failed"
    assert failure.row_count == nil
    assert failure.summary == "Parqet token keepalive crashed"

    assert [error] = failure.errors
    assert error.phase == "worker"
    assert error.kind == "unexpected_exception"
    assert error.code == "RuntimeError"
    refute inspect(failure) =~ raw_exception_text
    refute inspect(failure) =~ "owner@example.com"
    refute inspect(failure) =~ "SECRET"

    status = Oauth.connection_status()
    assert status.keepalive.last_status == "error"
    assert status.keepalive.last_detail == "Parqet token keepalive crashed"
  end

  test "rent worker aggregates portfolio push errors into one partial failure" do
    seed_token()
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    Application.put_env(:mcp, :parqet_rent_materializer, fn ->
      %{"affected_portfolios" => ["private-portfolio-a", "private-portfolio-b"]}
    end)

    Application.put_env(:mcp, :parqet_rent_syncer, fn
      "private-portfolio-a" ->
        {:ok, %{activities_pushed: 1, quotes_pushed: 0, errors: []}}

      "private-portfolio-b" ->
        {:ok,
         %{
           activities_pushed: 0,
           quotes_pushed: 0,
           errors: ["holding Private Home: token=must-not-be-stored"]
         }}
    end)

    assert RentSyncWorker.perform(%Oban.Job{args: %{}}) == :ok

    assert_receive {:sync_failure, failure}
    assert failure.mcp == "parqet"
    assert failure.source_id == "parqet"
    assert failure.resource == "rent_push"
    assert failure.outcome == "partial"
    assert failure.row_count == 1
    assert [%{kind: "component_errors", phase: "portfolio_push"}] = failure.errors
    refute inspect(failure) =~ "private-portfolio"
    refute inspect(failure) =~ "Private Home"
    refute inspect(failure) =~ "must-not-be-stored"
  end

  test "rent worker records a bounded failure when materialization crashes" do
    test_pid = self()
    raw_exception_text = "private rent materialization owner@example.com token=SECRET"

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    Application.put_env(:mcp, :parqet_rent_materializer, fn ->
      raise raw_exception_text
    end)

    assert_raise RuntimeError, raw_exception_text, fn ->
      RentSyncWorker.perform(%Oban.Job{args: %{}})
    end

    assert_receive {:sync_failure, failure}
    assert failure.resource == "rent_push"
    assert failure.outcome == "failed"
    assert failure.row_count == nil

    assert [%{phase: "worker", kind: "unexpected_exception", code: "RuntimeError"}] =
             failure.errors

    refute inspect(failure) =~ raw_exception_text
    refute inspect(failure) =~ "owner@example.com"
    refute inspect(failure) =~ "SECRET"
  end

  test "rent worker records a bounded failure when a portfolio push crashes" do
    seed_token()
    test_pid = self()
    raw_exception_text = "private portfolio owner@example.com token=SECRET"

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    Application.put_env(:mcp, :parqet_rent_materializer, fn ->
      %{"affected_portfolios" => ["private-portfolio"]}
    end)

    Application.put_env(:mcp, :parqet_rent_syncer, fn _portfolio_id ->
      raise raw_exception_text
    end)

    assert_raise RuntimeError, raw_exception_text, fn ->
      RentSyncWorker.perform(%Oban.Job{args: %{}})
    end

    assert_receive {:sync_failure, failure}
    assert failure.resource == "rent_push"
    assert failure.outcome == "failed"
    assert failure.row_count == nil

    assert [%{phase: "worker", kind: "unexpected_exception", code: "RuntimeError"}] =
             failure.errors

    refute inspect(failure) =~ raw_exception_text
    refute inspect(failure) =~ "private-portfolio"
    refute inspect(failure) =~ "owner@example.com"
    refute inspect(failure) =~ "SECRET"
  end

  test "get_valid_access_token returns nil when the refresh is rejected" do
    seed_token(expires_in_ms: -1000, refresh_token: "rt-x")
    stub_poster(fn _u, _p -> {:ok, 400, "nope"} end)
    assert Oauth.get_valid_access_token() == nil
  end

  test "token_request rejects a 2xx body without an access_token" do
    seed_token(expires_in_ms: -1000)
    stub_poster(fn _u, _p -> {:ok, 200, ~s({"no_token":true})} end)
    assert Oauth.get_valid_access_token() == nil
  end

  test "exchange_code surfaces a token endpoint error and stays disconnected" do
    url = Oauth.build_authorize_url()
    state = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")
    stub_poster(fn _u, _p -> {:ok, 400, "denied"} end)

    assert {:error, msg} = Oauth.exchange_code("code", state)
    assert msg =~ "400"
    refute Oauth.connected?()
  end

  test "connection_status reflects a stored token's scope and write capability" do
    seed_token()
    s = Oauth.connection_status()
    assert s.connected
    assert s.client_configured
    assert s.has_write_scope
    refute s.token_expired
  end
end
