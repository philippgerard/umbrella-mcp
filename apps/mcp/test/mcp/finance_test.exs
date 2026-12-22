defmodule Mcp.FinanceTest.OkSource do
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "ok"
  @impl true
  def label, do: "OK source"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts), do: {:ok, %{currencies: %{"EUR" => 100.0}, note: "n"}}
  @impl true
  def balances, do: {:ok, [%{"type" => "cash", "amount" => 5.0, "currency" => "EUR"}]}
  @impl true
  def holdings, do: {:ok, [%{"symbol" => "AAA"}]}
end

defmodule Mcp.FinanceTest.MinimalSource do
  # Required callbacks only — omits the optional balances/0 + holdings/0.
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "min"
  @impl true
  def label, do: "Minimal source"
  @impl true
  def available?, do: false
  @impl true
  def net_worth(_opts), do: {:unavailable, "not configured"}
end

defmodule Mcp.FinanceTest.ErrorSource do
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "err"
  @impl true
  def label, do: "Error source"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts), do: {:error, "boom"}
  @impl true
  def balances, do: {:error, "boom"}
end

defmodule Mcp.FinanceTest.RaisingSource do
  # A configured source whose call RAISES (e.g. a transient DB fault) instead of
  # returning {:error, _}. The aggregator must isolate it, not crash the whole call.
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "boom"
  @impl true
  def label, do: "Raising source"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts), do: raise("kaboom")
  @impl true
  def balances, do: raise("kaboom")
end

defmodule Mcp.FinanceTest.RaisingAvailabilitySource do
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "raising_availability"
  @impl true
  def label, do: "Raising availability source"
  @impl true
  def available?, do: raise("availability kaboom")
  @impl true
  def net_worth(_opts), do: raise("net worth must not run")
end

defmodule Mcp.FinanceTest.ExitingAvailabilitySource do
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "exiting_availability"
  @impl true
  def label, do: "Exiting availability source"
  @impl true
  def available?, do: exit(:availability_down)
  @impl true
  def net_worth(_opts), do: raise("net worth must not run")
end

defmodule Mcp.FinanceTest.CustomScopeSource do
  @behaviour Mcp.Finance.AccountSource
  @impl true
  def source_id, do: "future_broker"
  @impl true
  def read_scope, do: "wealth:read"
  @impl true
  def label, do: "Future broker"
  @impl true
  def available?, do: true
  @impl true
  def net_worth(_opts), do: {:ok, %{currencies: %{}}}
end

defmodule Mcp.FinanceTest do
  @moduledoc """
  The Finance aggregator's honest composition: per-source, per-currency, with NO
  fabricated cross-source/cross-currency total. Uses injected fake sources so the
  aggregator is exercised without the live Parqet/Alpaca network paths; the real
  Bank/Alpaca adapters are checked degrading to `unavailable` when unconfigured.
  """
  use ExUnit.Case, async: false

  alias Mcp.Finance

  alias Mcp.FinanceTest.{
    CustomScopeSource,
    ErrorSource,
    ExitingAvailabilitySource,
    MinimalSource,
    OkSource,
    RaisingAvailabilitySource,
    RaisingSource
  }

  alias Mcp.Repos.Bank, as: BankRepo
  alias Mcp.Repos.Scalable, as: ScalableRepo

  setup do
    Application.put_env(:mcp, :finance_sources, [OkSource, MinimalSource, ErrorSource])
    on_exit(fn -> Application.delete_env(:mcp, :finance_sources) end)
    :ok
  end

  test "net_worth composes the three statuses and computes NO grand total" do
    %{sources: rows, note: note} = Finance.net_worth()

    assert Enum.map(rows, & &1.source) == ["ok", "min", "err"]

    by_id = Map.new(rows, &{&1.source, &1})
    assert by_id["ok"].status == "ok"
    assert by_id["ok"].currencies == %{"EUR" => 100.0}
    assert by_id["min"].status == "unavailable"
    assert by_id["min"].reason == "not configured"
    assert by_id["err"].status == "error"
    assert by_id["err"].error == "boom"

    # The honesty invariant: no cross-source/cross-currency total anywhere.
    assert note =~ "No cross-source"
    refute Map.has_key?(Finance.net_worth(), :total)
    refute Map.has_key?(Finance.net_worth(), :grand_total)
  end

  test "balances/holdings only include sources that export the optional callback" do
    %{sources: bal} = Finance.balances()
    # OkSource + ErrorSource export balances/0; MinimalSource does not.
    assert Enum.map(bal, & &1.source) |> Enum.sort() == ["err", "ok"]

    assert Enum.find(bal, &(&1.source == "ok")).items == [
             %{"type" => "cash", "amount" => 5.0, "currency" => "EUR"}
           ]

    %{sources: hold} = Finance.holdings()
    # Only OkSource exports holdings/0.
    assert Enum.map(hold, & &1.source) == ["ok"]
  end

  test "a source that RAISES is isolated as error; healthy sources still render" do
    Application.put_env(:mcp, :finance_sources, [OkSource, RaisingSource])

    nw = Map.new(Finance.net_worth().sources, &{&1.source, &1})
    assert nw["ok"].status == "ok"
    assert nw["boom"].status == "error"
    assert nw["boom"].error == "source failed unexpectedly"

    bal = Map.new(Finance.balances().sources, &{&1.source, &1})
    assert bal["ok"].status == "ok"
    assert bal["boom"].status == "error"
  end

  test "raising and exiting availability checks are isolated without reordering sources" do
    Application.put_env(:mcp, :finance_sources, [
      RaisingAvailabilitySource,
      OkSource,
      ExitingAvailabilitySource
    ])

    rows = Finance.net_worth().sources
    assert Enum.map(rows, & &1.source) == ["raising_availability", "ok", "exiting_availability"]

    raising = Enum.at(rows, 0)
    assert raising.available == false
    assert raising.status == "error"
    assert raising.error == "availability check failed: source failed unexpectedly"

    assert Enum.at(rows, 1).status == "ok"

    exiting = Enum.at(rows, 2)
    assert exiting.available == false
    assert exiting.status == "error"
    assert exiting.error == "availability check failed: source failed unexpectedly"
  end

  test "source read scopes preserve configured order and allow an explicit namespace" do
    Application.put_env(:mcp, :finance_sources, [OkSource, CustomScopeSource, MinimalSource])

    assert Finance.source_read_scopes() == ["ok:read", "wealth:read", "min:read"]
  end

  describe "real adapters degrade honestly when unconfigured" do
    setup do
      bank_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BankRepo, shared: true)
      scalable_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(ScalableRepo, shared: true)

      prev =
        {Application.get_env(:mcp, :alpaca_api_key),
         Application.get_env(:mcp, :alpaca_secret_key)}

      Application.delete_env(:mcp, :alpaca_api_key)
      Application.delete_env(:mcp, :alpaca_secret_key)

      on_exit(fn ->
        {k, s} = prev
        if k, do: Application.put_env(:mcp, :alpaca_api_key, k)
        if s, do: Application.put_env(:mcp, :alpaca_secret_key, s)
        Ecto.Adapters.SQL.Sandbox.stop_owner(bank_owner)
        Ecto.Adapters.SQL.Sandbox.stop_owner(scalable_owner)
      end)

      :ok
    end

    test "bank is unavailable with an empty cache (no network)" do
      refute Mcp.Finance.Source.Bank.available?()
      assert {:unavailable, _} = Mcp.Finance.Source.Bank.net_worth([])
      assert {:unavailable, _} = Mcp.Finance.Source.Bank.balances()
    end

    test "alpaca is unavailable without credentials (short-circuits before any call)" do
      refute Mcp.Finance.Source.Alpaca.available?()
      assert {:unavailable, _} = Mcp.Finance.Source.Alpaca.net_worth([])
      assert {:unavailable, _} = Mcp.Finance.Source.Alpaca.holdings()
    end

    test "Scalable is registered under its own read scope and unavailable before OAuth" do
      assert Mcp.Finance.Source.Scalable.read_scope() == "scalable:read"
      refute Mcp.Finance.Source.Scalable.available?()

      assert {:unavailable, "Scalable Capital is not connected"} =
               Mcp.Finance.Source.Scalable.net_worth([])
    end
  end
end
