# Fake sources for the aggregator (distinct names from finance_test's fakes so
# both files can be compiled in one `mix test` run).
defmodule Mcp.FinanceSourcesTest.EurSource do
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "eur"
  @impl true
  def label, do: "EUR source"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts),
    do: {:ok, %{currencies: %{"EUR" => 100.0}, detail: %{kind: "test"}, note: "eur note"}}

  @impl true
  def balances, do: {:ok, [%{"type" => "cash", "amount" => 5.0, "currency" => "EUR"}]}
  @impl true
  def holdings, do: {:ok, [%{"symbol" => "AAA"}]}
end

defmodule Mcp.FinanceSourcesTest.UsdSource do
  # Required callbacks only — no detail/note, no optional balances/holdings.
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "usd"
  @impl true
  def label, do: "USD source"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts), do: {:ok, %{currencies: %{"USD" => 200.0}}}
end

defmodule Mcp.FinanceSourcesTest.ExitSource do
  # A configured source whose call EXITS (not raises) — must hit the aggregator's
  # `catch :exit` clause, isolated as an error.
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "gone"
  @impl true
  def label, do: "Exiting source"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts), do: exit(:boom)
end

defmodule Mcp.FinanceSourcesTest do
  @moduledoc """
  Per-source finance adapters (Alpaca/Parqet/Bank) against their existing seams,
  plus the aggregator branches finance_test does not exercise (no sources,
  multi-currency, exit isolation, detail/note propagation) and the finance_* tool
  wrappers.
  """
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers

  alias Mcp.Finance
  alias Mcp.Finance.Source
  alias Mcp.FinanceSourcesTest.{EurSource, UsdSource, ExitSource}
  alias Mcp.Parqet
  alias Mcp.Repos.Auth
  alias Mcp.Repos.Bank, as: BankRepo
  alias Mcp.Repos.Parqet, as: ParqetRepo
  alias Mcp.Bank.{Account, BalanceHistory, Session}

  # ── Mcp.Finance aggregation (complements finance_test) ──────────────────────

  describe "Finance aggregation" do
    setup do
      on_exit(fn -> Application.delete_env(:mcp, :finance_sources) end)
      :ok
    end

    test "no sources -> empty rows, still honest note" do
      Application.put_env(:mcp, :finance_sources, [])
      assert %{sources: [], note: note} = Finance.net_worth()
      assert note =~ "No cross-source"
      assert %{sources: []} = Finance.balances()
      assert %{sources: []} = Finance.holdings()
    end

    test "multi-currency sources keep their own currency and are never summed" do
      Application.put_env(:mcp, :finance_sources, [EurSource, UsdSource])
      result = Finance.net_worth()
      by_id = Map.new(result.sources, &{&1.source, &1})

      assert by_id["eur"].currencies == %{"EUR" => 100.0}
      assert by_id["usd"].currencies == %{"USD" => 200.0}
      refute Map.has_key?(result, :total)
      refute Map.has_key?(result, :grand_total)
    end

    test "an ok net_worth row carries the source's detail + note" do
      Application.put_env(:mcp, :finance_sources, [EurSource])
      row = hd(Finance.net_worth().sources)
      assert row.detail == %{kind: "test"}
      assert row.note == "eur note"
    end

    test "a source that EXITS is isolated as error" do
      Application.put_env(:mcp, :finance_sources, [EurSource, ExitSource])
      by_id = Map.new(Finance.net_worth().sources, &{&1.source, &1})
      assert by_id["eur"].status == "ok"
      assert by_id["gone"].status == "error"
      assert by_id["gone"].error == "source failed unexpectedly"
    end
  end

  # ── Source.Alpaca (configured, via the :alpaca_request seam) ─────────────────

  describe "Source.Alpaca configured" do
    setup do
      Application.put_env(:mcp, :alpaca_api_key, "key-test")
      Application.put_env(:mcp, :alpaca_secret_key, "secret-test")
      Application.put_env(:mcp, :alpaca_paper, true)

      on_exit(fn ->
        Application.delete_env(:mcp, :alpaca_api_key)
        Application.delete_env(:mcp, :alpaca_secret_key)
        Application.delete_env(:mcp, :alpaca_paper)
        Application.delete_env(:mcp, :alpaca_request)
      end)

      :ok
    end

    defp stub_alpaca(fun), do: Application.put_env(:mcp, :alpaca_request, fun)
    defp finch_ok(status, body), do: {:ok, %Finch.Response{status: status, body: body}}

    test "available? is true with credentials set" do
      assert Source.Alpaca.available?()
    end

    test "net_worth maps equity, detail and account currency" do
      stub_alpaca(fn :get, _url, nil ->
        finch_ok(
          200,
          ~s({"currency":"EUR","equity":"123.45","cash":"10","long_market_value":"100","status":"ACTIVE"})
        )
      end)

      assert {:ok, m} = Source.Alpaca.net_worth([])
      assert m.currencies == %{"EUR" => 123.45}
      assert m.detail == %{cash: 10.0, long_market_value: 100.0, account_status: "ACTIVE"}
      assert m.note =~ "EUR"
    end

    test "balances returns cash + buying_power lines (defaulting currency to USD)" do
      stub_alpaca(fn :get, _url, nil -> finch_ok(200, ~s({"cash":"50","buying_power":"75"})) end)

      assert {:ok, rows} = Source.Alpaca.balances()

      assert rows == [
               %{"type" => "cash", "amount" => 50.0, "currency" => "USD"},
               %{"type" => "buying_power", "amount" => 75.0, "currency" => "USD"}
             ]
    end

    test "holdings maps open positions to holding rows" do
      stub_alpaca(fn :get, url, nil ->
        if url =~ "/positions",
          do:
            finch_ok(
              200,
              ~s([{"symbol":"AAPL","qty":"3","market_value":"600","unrealized_pl":"12"}])
            ),
          else: finch_ok(200, ~s({"currency":"USD","equity":"1"}))
      end)

      assert {:ok, [h]} = Source.Alpaca.holdings()

      assert h == %{
               "symbol" => "AAPL",
               "qty" => 3.0,
               "market_value" => 600.0,
               "currency" => "USD",
               "unrealized_pl" => 12.0
             }
    end

    test "holdings surfaces a positions error" do
      stub_alpaca(fn :get, url, nil ->
        if url =~ "/positions",
          do: finch_ok(500, ~s({"message":"down"})),
          else: finch_ok(200, ~s({"equity":"1"}))
      end)

      assert {:error, msg} = Source.Alpaca.holdings()
      assert msg =~ "Alpaca 500"
    end

    test "holdings returns [] when positions is not a list" do
      stub_alpaca(fn :get, url, nil ->
        if url =~ "/positions",
          do: finch_ok(200, ~s({"not":"a list"})),
          else: finch_ok(200, ~s({"equity":"1"}))
      end)

      assert {:ok, []} = Source.Alpaca.holdings()
    end

    test "net_worth surfaces an account error" do
      stub_alpaca(fn :get, _url, nil -> finch_ok(500, ~s({"message":"boom"})) end)
      assert {:error, msg} = Source.Alpaca.net_worth([])
      assert msg =~ "Alpaca 500"
    end

    test "net_worth errors on an unexpected (non-map) account payload" do
      stub_alpaca(fn :get, _url, nil -> finch_ok(200, ~s([1,2,3])) end)
      assert {:error, msg} = Source.Alpaca.net_worth([])
      assert msg =~ "unexpected account payload"
    end
  end

  describe "Source.Alpaca unconfigured" do
    setup do
      prev =
        {Application.get_env(:mcp, :alpaca_api_key),
         Application.get_env(:mcp, :alpaca_secret_key)}

      Application.delete_env(:mcp, :alpaca_api_key)
      Application.delete_env(:mcp, :alpaca_secret_key)

      on_exit(fn ->
        {k, s} = prev
        if k, do: Application.put_env(:mcp, :alpaca_api_key, k)
        if s, do: Application.put_env(:mcp, :alpaca_secret_key, s)
      end)

      :ok
    end

    test "every read degrades to :unavailable without credentials" do
      refute Source.Alpaca.available?()
      assert {:unavailable, _} = Source.Alpaca.net_worth([])
      assert {:unavailable, _} = Source.Alpaca.balances()
      assert {:unavailable, _} = Source.Alpaca.holdings()
    end
  end

  # ── Source.Parqet (via Mcp.Parqet.Sync + the :parqet_api_request seam) ────────

  describe "Source.Parqet" do
    setup do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(ParqetRepo, shared: true)
      auth = Ecto.Adapters.SQL.Sandbox.start_owner!(Auth, shared: true)
      Application.put_env(:mcp, :parqet_client_id, "test-client")

      on_exit(fn ->
        Application.delete_env(:mcp, :parqet_client_id)
        Application.delete_env(:mcp, :parqet_api_request)
        Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
        Ecto.Adapters.SQL.Sandbox.stop_owner(auth)
      end)

      :ok
    end

    defp seed_parqet_token do
      iso = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

      expires_at =
        DateTime.utc_now()
        |> DateTime.add(3_600_000, :millisecond)
        |> DateTime.truncate(:millisecond)
        |> DateTime.to_iso8601()

      ParqetRepo.query!(
        "INSERT INTO parqet_tokens (id, access_token, refresh_token, token_type, scope, expires_at, obtained_at, updated_at) VALUES (1, ?, ?, 'Bearer', 'portfolio:read portfolio:write', ?, ?, ?)",
        ["at-1", "rt-1", expires_at, iso, iso]
      )
    end

    test "available? is always true (local store backs net worth)" do
      assert Source.Parqet.available?()
    end

    test "net_worth reports the live FX-converted Parqet total" do
      seed_parqet_token()

      Application.put_env(:mcp, :parqet_api_request, fn
        :get, url, _t, nil ->
          assert String.ends_with?(url, "/portfolios")
          {:ok, 200, ~s({"items":[{"id":"PQ1","name":"Portfolio A","currency":"EUR"}]})}

        :post, _u, _t, _b ->
          {:ok, 200, ~s({"netAllocations":{"net":900},"holdings":[]})}
      end)

      assert {:ok, m} = Source.Parqet.net_worth(currency: "EUR")
      assert m.currencies == %{"EUR" => 900}
      assert m.detail.valuation_source == "parqet_performance"
      assert m.detail.portfolio_count == 1
      assert m.note =~ "Managed total"
    end

    test "net_worth falls back to the LOCAL store when Parqet is unreachable" do
      # No token seeded → the client returns :not_connected without any network.
      Parqet.create_portfolio("Local", "EUR")

      assert {:ok, m} = Source.Parqet.net_worth([])
      assert Map.has_key?(m.currencies, "EUR")
      assert m.detail.valuation_source == "local_fallback"
      assert m.note =~ "LOCAL store only"
    end

    test "balances lists local cash accounts" do
      pf = Parqet.create_portfolio("Cash", "EUR")

      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "cash",
        "name" => "Checking",
        "currency" => "EUR"
      })

      assert {:ok, [cash]} = Source.Parqet.balances()
      assert cash["name"] == "Checking"
      assert cash["portfolio"] == "Cash"
    end

    test "holdings lists local positions with nils dropped" do
      pf = Parqet.create_portfolio("Invest", "EUR")

      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "security",
        "name" => "ACME",
        "isin" => "DE0007164600",
        "currency" => "EUR"
      })

      assert {:ok, [h]} = Source.Parqet.holdings()
      assert h["portfolio"] == "Invest"
      assert h["name"] == "ACME"
      assert h["kind"] == "security"
      assert h["isin"] == "DE0007164600"
      refute Map.has_key?(h, "symbol")
    end
  end

  # ── Source.Bank (local AISP cache, no network) ───────────────────────────────

  describe "Source.Bank" do
    setup do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(BankRepo, shared: true)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
      :ok
    end

    test "available? false on an empty cache, true once accounts are synced" do
      refute Source.Bank.available?()
      seed_bank_account("acc-1", "Checking", "EUR")
      assert Source.Bank.available?()
    end

    test "net_worth sums each account's representative balance, grouped by currency" do
      seed_bank_account("acc-1", "Checking", "EUR")
      seed_bank_account("acc-2", "Dollars", "USD")
      # acc-1: CLBD preferred over XPCD; acc-2: single CLBD line.
      seed_balance("acc-1", "CLBD", 150_000, "EUR")
      seed_balance("acc-1", "XPCD", 140_000, "EUR")
      seed_balance("acc-2", "CLBD", 200_000, "USD")

      assert {:ok, m} = Source.Bank.net_worth([])
      assert m.currencies == %{"EUR" => 1500.0, "USD" => 2000.0}
      assert m.detail == %{account_count: 2}
    end

    test "balances returns per-account latest-balance snapshots" do
      seed_bank_account("acc-1", "Checking", "EUR")
      seed_balance("acc-1", "CLBD", 150_000, "EUR")

      assert {:ok, [row]} = Source.Bank.balances()
      assert row["account"] == "Checking"
      assert row["balance_type"] == "CLBD"
      assert row["amount"] == 1500.0
      assert row["currency"] == "EUR"
    end

    test "net_worth falls back to the first balance when no priority type matches" do
      seed_bank_account("acc-1", "Checking", "EUR")
      seed_balance("acc-1", "OTHER", 99_900, "EUR")

      assert {:ok, m} = Source.Bank.net_worth([])
      assert m.currencies == %{"EUR" => 999.0}
    end

    test "is unavailable (not an error) on an empty cache" do
      assert {:unavailable, _} = Source.Bank.net_worth([])
      assert {:unavailable, _} = Source.Bank.balances()
    end

    defp seed_bank_account(uid, name, currency) do
      BankRepo.insert!(%Session{
        session_id: "sess-#{uid}",
        aspsp_name: "Test Bank",
        aspsp_country: "DE",
        psu_type: "personal",
        created_at: "2026-06-01",
        status: "active"
      })

      BankRepo.insert!(%Account{
        uid: uid,
        session_id: "sess-#{uid}",
        name: name,
        currency: currency,
        iban: "DE00"
      })
    end

    defp seed_balance(uid, type, cents, currency) do
      BankRepo.insert!(%BalanceHistory{
        account_uid: uid,
        snapshot_at: "2026-06-02T08:00:00Z",
        balance_type: type,
        amount_cents: cents,
        currency: currency
      })
    end
  end

  # ── finance_* tool wrappers (execute/2 via ToolHelpers) ──────────────────────

  describe "finance tools" do
    setup do
      Application.put_env(:mcp, :finance_sources, [EurSource])
      on_exit(fn -> Application.delete_env(:mcp, :finance_sources) end)
      :ok
    end

    test "net_worth tool returns the per-source view (and accepts a currency hint)" do
      assert {:ok, %{"sources" => [row], "note" => note}} =
               call_tool(Mcp.Tools.FinanceNetWorth, %{})

      assert row["source"] == "eur"
      assert row["status"] == "ok"
      assert note =~ "No cross-source"

      assert {:ok, %{"sources" => [_]}} =
               call_tool(Mcp.Tools.FinanceNetWorth, %{currency: "USD"})
    end

    test "balances tool returns the per-source items" do
      assert {:ok, %{"sources" => [row]}} = call_tool(Mcp.Tools.FinanceBalances, %{})
      assert row["source"] == "eur"
      assert row["items"] == [%{"type" => "cash", "amount" => 5.0, "currency" => "EUR"}]
    end

    test "holdings tool returns the per-source items" do
      assert {:ok, %{"sources" => [row]}} = call_tool(Mcp.Tools.FinanceHoldings, %{})
      assert row["items"] == [%{"symbol" => "AAA"}]
    end
  end
end
