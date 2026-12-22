defmodule Mcp.ParqetBranchesTest do
  @moduledoc "Branch coverage for Mcp.Parqet paths not hit by parqet_test/parqet_tools_test."
  use ExUnit.Case, async: false

  alias Mcp.Repos.Parqet, as: Repo
  alias Mcp.Parqet

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp portfolio(name \\ "PF"), do: Parqet.create_portfolio(name, "EUR")["id"]

  defp holding(pid, attrs),
    do: Parqet.create_holding(Map.merge(%{"portfolio_id" => pid, "currency" => "EUR"}, attrs))

  describe "external_id edge cases" do
    test "nil renders as empty string (same as \"\")" do
      assert Parqet.external_id("x", [nil]) == Parqet.external_id("x", [""])
    end

    test "non-integral large float keeps a decimal and stays deterministic" do
      a = Parqet.external_id("x", [1.0e16])
      assert a == Parqet.external_id("x", [1.0e16])
      assert String.starts_with?(a, "pmcp_x_")
      # >= 1e15 floats are NOT collapsed like JS String(1.0), so distinct from the trunc
      assert Parqet.external_id("x", [1.0e16]) !=
               Parqet.external_id("x", [10_000_000_000_000_000])
    end
  end

  test "rename_portfolio persists the new name" do
    pid = portfolio("Before")
    assert :ok = Parqet.rename_portfolio(pid, "After")
    assert Parqet.get_portfolio(pid)["name"] == "After"
  end

  describe "push mirror state" do
    test "set_portfolio_parqet_id sets then clears" do
      pid = portfolio()
      Parqet.set_portfolio_parqet_id(pid, "parqet-1")
      assert Parqet.get_portfolio(pid)["parqet_portfolio_id"] == "parqet-1"
      Parqet.set_portfolio_parqet_id(pid, nil)
      assert Parqet.get_portfolio(pid)["parqet_portfolio_id"] == nil
    end

    test "set_holding_parqet_id remembers the remote holding id" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "cash", "name" => "W"})
      Parqet.set_holding_parqet_id(h["id"], "ph-9")
      assert Parqet.get_holding(h["id"])["parqet_holding_id"] == "ph-9"
    end

    test "record + supersede surfaces a stale view; record is idempotent" do
      pid = portfolio()
      Parqet.record_parqet_view(pid, "pv-1")
      # second record for the same parqet id is a no-op (ON CONFLICT DO NOTHING)
      Parqet.record_parqet_view(pid, "pv-1")
      Parqet.supersede_parqet_view("pv-1")

      stale = Parqet.list_stale_parqet_views()

      assert Enum.any?(
               stale,
               &(&1["parqet_portfolio_id"] == "pv-1" and &1["status"] == "superseded")
             )
    end
  end

  describe "unpushed / mark-pushed worklists" do
    test "activities move off the unpushed list once marked" do
      pid = portfolio()

      act =
        Parqet.create_activity(%{
          "portfolio_id" => pid,
          "type" => "buy",
          "datetime" => "2026-01-01T00:00:00Z",
          "isin" => "DE1"
        })

      assert Enum.map(Parqet.unpushed_activities(pid), & &1["id"]) == [act["id"]]
      assert :ok = Parqet.mark_activity_pushed(act["id"])
      assert Parqet.unpushed_activities(pid) == []
    end

    test "quotes move off the unpushed list once marked" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

      q =
        Parqet.create_quote(%{
          "holding_id" => h["id"],
          "datetime" => "2026-01-01",
          "price" => 100.0,
          "currency" => "EUR"
        })

      assert Enum.map(Parqet.unpushed_quotes(h["id"]), & &1["id"]) == [q["id"]]
      assert :ok = Parqet.mark_quote_pushed(q["id"])
      assert Parqet.unpushed_quotes(h["id"]) == []
    end

    test "reset_push_state re-arms every activity and quote for the next sync" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

      act =
        Parqet.create_activity(%{
          "portfolio_id" => pid,
          "holding_id" => h["id"],
          "type" => "buy",
          "datetime" => "2026-01-01T00:00:00Z",
          "isin" => "DE1"
        })

      q =
        Parqet.create_quote(%{
          "holding_id" => h["id"],
          "datetime" => "2026-01-01",
          "price" => 100.0,
          "currency" => "EUR"
        })

      Parqet.mark_activity_pushed(act["id"])
      Parqet.mark_quote_pushed(q["id"])
      Parqet.set_portfolio_parqet_id(pid, "parqet-1")
      Parqet.set_holding_parqet_id(h["id"], "ph-1")

      assert :ok = Parqet.reset_push_state(pid)
      assert length(Parqet.unpushed_activities(pid)) == 1
      assert length(Parqet.unpushed_quotes(h["id"])) == 1
      assert Parqet.get_portfolio(pid)["parqet_portfolio_id"] == nil
      assert Parqet.get_holding(h["id"])["parqet_holding_id"] == nil
    end
  end

  describe "sync log" do
    test "log_sync appends; recent_sync_log filters by portfolio and clamps a bad limit" do
      pid = portfolio()

      assert :ok =
               Parqet.log_sync(%{
                 "portfolio_id" => pid,
                 "operation" => "sync",
                 "status" => "ok",
                 "detail" => "d"
               })

      scoped = Parqet.recent_sync_log(pid)
      assert Enum.any?(scoped, &(&1["operation"] == "sync"))
      assert Enum.any?(Parqet.recent_sync_log(), &(&1["portfolio_id"] == pid))
      # non-positive limit falls back to the default (no crash, still a list)
      assert is_list(Parqet.recent_sync_log(pid, -5))
    end
  end

  describe "getters / unknown-id guards" do
    test "get_activity and get_quote fetch by id" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

      act =
        Parqet.create_activity(%{
          "portfolio_id" => pid,
          "type" => "buy",
          "datetime" => "2026-01-01T00:00:00Z",
          "isin" => "DE1"
        })

      q =
        Parqet.create_quote(%{
          "holding_id" => h["id"],
          "datetime" => "2026-01-01",
          "price" => 100.0,
          "currency" => "EUR"
        })

      assert Parqet.get_activity(act["id"])["id"] == act["id"]
      assert Parqet.get_quote(q["id"])["id"] == q["id"]
    end

    test "void on an unknown id returns false" do
      refute Parqet.void_activity("nope")
      refute Parqet.void_quote("nope")
    end

    test "update on an unknown id returns nil" do
      assert Parqet.update_holding("x", %{}) == nil
      assert Parqet.update_activity("x", %{}) == nil
      assert Parqet.update_rent_schedule("x", %{}) == nil
    end
  end

  describe "create_holding metadata handling" do
    test "a map metadata is JSON-encoded; a binary is stored verbatim" do
      pid = portfolio()
      hm = holding(pid, %{"kind" => "custom", "name" => "Map", "metadata" => %{"a" => 1}})
      assert Jason.decode!(hm["metadata"]) == %{"a" => 1}

      hb = holding(pid, %{"kind" => "custom", "name" => "Bin", "metadata" => "raw"})
      assert hb["metadata"] == "raw"
    end

    test "a commodity derives its dedup key from metal/purity/unit" do
      pid = portfolio()

      h =
        holding(pid, %{
          "kind" => "commodity",
          "name" => "Gold",
          "metal" => "gold",
          "commodity_purity" => 999.9,
          "commodity_unit" => "g"
        })

      assert String.starts_with?(h["external_id"], "pmcp_hold_")
    end
  end

  describe "rent schedules" do
    test "list filters by status and holding" do
      pid = portfolio()
      flat = holding(pid, %{"kind" => "real_estate", "name" => "Flat"})

      active =
        Parqet.create_rent_schedule(%{
          "portfolio_id" => pid,
          "holding_id" => flat["id"],
          "amount" => 1000.0,
          "start_date" => "2026-01-01"
        })

      paused =
        Parqet.create_rent_schedule(%{
          "portfolio_id" => pid,
          "holding_id" => flat["id"],
          "amount" => 500.0,
          "start_date" => "2026-01-01"
        })

      Parqet.update_rent_schedule(paused["id"], %{"status" => "paused"})

      default_ids = Parqet.list_rent_schedules() |> Enum.map(& &1["id"])
      assert active["id"] in default_ids
      refute paused["id"] in default_ids

      all_ids = Parqet.list_rent_schedules(%{"include_inactive" => true}) |> Enum.map(& &1["id"])
      assert paused["id"] in all_ids

      scoped = Parqet.list_rent_schedules(%{"holding_id" => flat["id"]})
      assert Enum.all?(scoped, &(&1["holding_id"] == flat["id"]))
    end

    test "set_rent_last_period records the cursor" do
      pid = portfolio()
      flat = holding(pid, %{"kind" => "real_estate", "name" => "Flat"})

      s =
        Parqet.create_rent_schedule(%{
          "portfolio_id" => pid,
          "holding_id" => flat["id"],
          "amount" => 1000.0,
          "start_date" => "2026-01-01"
        })

      assert :ok = Parqet.set_rent_last_period(s["id"], "2026-03")
      assert Parqet.get_rent_schedule(s["id"])["last_period"] == "2026-03"
    end

    test "materialize_rent is idempotent on (holding, period)" do
      pid = portfolio()
      flat = holding(pid, %{"kind" => "real_estate", "name" => "Flat"})

      r = %{
        "portfolio_id" => pid,
        "holding_id" => flat["id"],
        "period" => "2026-01",
        "due_iso" => "2026-01-01T00:00:00Z",
        "type" => "dividend",
        "amount" => 500.0,
        "currency" => "EUR",
        "description" => "Rent"
      }

      first = Parqet.materialize_rent(r)
      assert first["created"]
      second = Parqet.materialize_rent(r)
      refute second["created"]
      assert second["activity"]["id"] == first["activity"]["id"]
    end

    test "materialize_all_rent posts due rent across active schedules" do
      pid = portfolio()
      flat = holding(pid, %{"kind" => "real_estate", "name" => "Flat"})

      Parqet.create_rent_schedule(%{
        "portfolio_id" => pid,
        "holding_id" => flat["id"],
        "amount" => 1000.0,
        "start_date" => "2026-01-01"
      })

      res = Parqet.materialize_all_rent()
      assert res["schedules"] >= 1
      assert res["posted"] > 0
      assert pid in res["affected_portfolios"]
    end
  end

  describe "due_periods math" do
    test "stops at end_date before now" do
      periods =
        Parqet.due_periods("2026-01-01", "2026-02-28", 1, ~U[2026-06-01 00:00:00Z])
        |> Enum.map(& &1["period"])

      assert periods == ["2026-01", "2026-02"]
    end

    test "an empty end_date is open-ended (runs to now)" do
      periods =
        Parqet.due_periods("2026-01-01", "", 1, ~U[2026-03-15 00:00:00Z])
        |> Enum.map(& &1["period"])

      assert periods == ["2026-01", "2026-02", "2026-03"]
    end

    test "a due date before start is skipped" do
      periods =
        Parqet.due_periods("2026-01-15", nil, 1, ~U[2026-03-10 00:00:00Z])
        |> Enum.map(& &1["period"])

      assert periods == ["2026-02", "2026-03"]
    end
  end

  describe "asset_value / annotate_holding" do
    test "asset_value nets buys against sells when there is no quote" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

      Parqet.create_activity(%{
        "portfolio_id" => pid,
        "holding_id" => h["id"],
        "type" => "buy",
        "datetime" => "2026-01-01T00:00:00Z",
        "shares" => 2,
        "price" => 100.0
      })

      Parqet.create_activity(%{
        "portfolio_id" => pid,
        "holding_id" => h["id"],
        "type" => "sell",
        "datetime" => "2026-02-01T00:00:00Z",
        "shares" => 1,
        "price" => 50.0
      })

      assert Parqet.asset_value(Parqet.get_holding(h["id"])) == 150.0
    end

    test "asset_value is nil with no quote and no activities" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "custom", "name" => "Empty"})
      assert Parqet.asset_value(Parqet.get_holding(h["id"])) == nil
    end

    test "annotate notes: commodity-not-valued mentions spot" do
      pid = portfolio()

      h =
        holding(pid, %{
          "kind" => "commodity",
          "name" => "Gold",
          "metal" => "gold",
          "commodity_unit" => "g"
        })

      ann = Parqet.annotate_holding(Parqet.get_holding(h["id"]))
      assert ann["market_value"] == nil
      assert ann["_note"] =~ "spot"
    end

    test "annotate notes: real_estate-not-valued asks to record a value" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "real_estate", "name" => "Land"})
      ann = Parqet.annotate_holding(Parqet.get_holding(h["id"]))
      assert ann["_note"] =~ "Record a value"
    end

    test "annotate notes: activity-valued flags ACQUISITION COST (no revaluation quote)" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "real_estate", "name" => "Flat"})

      Parqet.create_activity(%{
        "portfolio_id" => pid,
        "holding_id" => h["id"],
        "type" => "buy",
        "datetime" => "2026-01-01T00:00:00Z",
        "shares" => 1,
        "price" => 400_000.0
      })

      ann = Parqet.annotate_holding(Parqet.get_holding(h["id"]))
      assert ann["market_value"] == 400_000.0
      assert ann["_note"] =~ "ACQUISITION COST"
    end

    test "annotate adds no note when valued by a quote" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

      Parqet.create_quote(%{
        "holding_id" => h["id"],
        "datetime" => "2026-01-01",
        "price" => 1234.0,
        "currency" => "EUR"
      })

      ann = Parqet.annotate_holding(Parqet.get_holding(h["id"]))
      assert ann["market_value"] == 1234.0
      refute Map.has_key?(ann, "_note")
    end

    test "annotate leaves a plain cash holding untouched" do
      pid = portfolio()
      h = holding(pid, %{"kind" => "cash", "name" => "Wallet"})
      stored = Parqet.get_holding(h["id"])
      assert Parqet.annotate_holding(stored) == stored
    end
  end

  test "linked_liabilities lists the debts secured against an asset" do
    pid = portfolio()
    house = holding(pid, %{"kind" => "real_estate", "name" => "House"})

    loan =
      holding(pid, %{
        "kind" => "cash",
        "name" => "Mortgage",
        "linked_holding_id" => house["id"],
        "principal" => 100.0
      })

    ids = Parqet.linked_liabilities(house["id"]) |> Enum.map(& &1["id"])
    assert loan["id"] in ids
  end

  test "compute_holding_equity reports unlinked debt, foreign cash, and nil-valued objects" do
    pid = portfolio()
    # an un-valued object -> equity/ltv are nil
    holding(pid, %{"kind" => "real_estate", "name" => "Land"})

    usd = holding(pid, %{"kind" => "cash", "name" => "USD wallet", "currency" => "USD"})

    Parqet.create_activity(%{
      "portfolio_id" => pid,
      "holding_id" => usd["id"],
      "type" => "deposit",
      "datetime" => "2026-01-01T00:00:00Z",
      "shares" => 100.0,
      "price" => 1
    })

    debt = holding(pid, %{"kind" => "cash", "name" => "Card debt", "principal" => 1000.0})

    Parqet.create_activity(%{
      "portfolio_id" => pid,
      "holding_id" => debt["id"],
      "type" => "withdrawal",
      "datetime" => "2026-01-01T00:00:00Z",
      "shares" => 1000.0,
      "price" => 1
    })

    report = Parqet.compute_holding_equity(pid)

    assert Enum.any?(report["unlinked_liabilities"], &(&1["outstanding"] == 1000.0))

    usd_acct = Enum.find(report["cash_accounts"], &(&1["currency"] == "USD"))
    assert usd_acct["in_base_currency"] == false

    land = Enum.find(report["objects"], &(&1["name"] == "Land"))
    assert land["asset_value"] == nil
    assert land["equity"] == nil
    assert land["ltv"] == nil
  end

  test "counts reports active portfolios, holdings, and activities" do
    pid = portfolio()
    holding(pid, %{"kind" => "cash", "name" => "Wallet"})

    Parqet.create_activity(%{
      "portfolio_id" => pid,
      "type" => "buy",
      "datetime" => "2026-01-01T00:00:00Z",
      "isin" => "DE1"
    })

    counts = Parqet.counts()
    assert counts["portfolios"] >= 1
    assert counts["holdings"] >= 1
    assert counts["activities"] >= 1
  end
end
