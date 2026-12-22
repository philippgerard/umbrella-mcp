defmodule Mcp.ParqetToolsTest do
  @moduledoc "Tool-wrapper (execute/2) coverage for the parqet tools."
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers
  alias Mcp.Parqet
  alias Mcp.Repos.Parqet, as: Repo

  alias Mcp.Tools.{
    ParqetAddActivities,
    ParqetAddActivity,
    ParqetAddCash,
    ParqetAddCommodity,
    ParqetAddCustom,
    ParqetAddLiability,
    ParqetAddRealEstate,
    ParqetArchiveHolding,
    ParqetArchivePortfolio,
    ParqetCreatePortfolio,
    ParqetCreateRentSchedule,
    ParqetDeleteActivity,
    ParqetGetPortfolio,
    ParqetGetSyncStatus,
    ParqetHelp,
    ParqetHoldingEquity,
    ParqetListActivities,
    ParqetListHoldings,
    ParqetListPortfolios,
    ParqetListQuotes,
    ParqetListRentSchedules,
    ParqetListStaleViews,
    ParqetLogRentalIncome,
    ParqetMarkViewDeleted,
    ParqetMaterializeRent,
    ParqetRevalueHolding,
    ParqetStatus,
    ParqetUpdateActivity,
    ParqetUpdateHolding,
    ParqetUpdateRentSchedule,
    ParqetVoidQuote
  }

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp portfolio(name \\ "Acme"), do: Parqet.create_portfolio(name, "EUR")["id"]

  defp holding(pid, attrs),
    do: Parqet.create_holding(Map.merge(%{"portfolio_id" => pid, "currency" => "EUR"}, attrs))

  # ── Portfolios ────────────────────────────────────────────────────────────────

  test "create_portfolio creates and echoes the portfolio" do
    assert {:ok, pf} =
             call_tool(ParqetCreatePortfolio, %{name: "Acme", base_currency: "EUR"})

    assert pf["name"] == "Acme" and pf["base_currency"] == "EUR"
    assert is_binary(pf["id"])
    assert Enum.any?(Parqet.list_portfolios(), &(&1["name"] == "Acme"))
  end

  test "create_portfolio defaults base_currency to EUR when omitted" do
    assert {:ok, pf} = call_tool(ParqetCreatePortfolio, %{name: "NoCur"})
    assert pf["base_currency"] == "EUR"
  end

  test "get_portfolio returns the portfolio with annotated holdings" do
    pid = portfolio()
    holding(pid, %{"kind" => "cash", "name" => "Wallet"})

    assert {:ok, pf} = call_tool(ParqetGetPortfolio, %{portfolio_id: pid})
    assert pf["id"] == pid
    assert [h] = pf["holdings"]
    assert h["name"] == "Wallet"
  end

  test "get_portfolio on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetGetPortfolio, %{portfolio_id: "nope"})
    assert msg =~ "Unknown portfolio"
  end

  test "list_portfolios honours include_archived" do
    keep = portfolio("Keep")
    gone = portfolio("Gone")
    Parqet.archive_portfolio(gone)

    assert {:ok, %{"portfolios" => visible}} = call_tool(ParqetListPortfolios, %{})
    ids = Enum.map(visible, & &1["id"])
    assert keep in ids and gone not in ids

    assert {:ok, %{"portfolios" => all}} =
             call_tool(ParqetListPortfolios, %{include_archived: true})

    assert gone in Enum.map(all, & &1["id"])
  end

  test "archive_portfolio previews without confirm and archives with confirm" do
    pid = portfolio("ToArchive")

    assert {:ok, %{"preview" => preview}} =
             call_tool(ParqetArchivePortfolio, %{portfolio_id: pid})

    assert preview["id"] == pid
    assert Enum.any?(Parqet.list_portfolios(), &(&1["id"] == pid))

    assert {:ok, %{"archived" => ^pid}} =
             call_tool(ParqetArchivePortfolio, %{portfolio_id: pid, confirm: true})

    refute Enum.any?(Parqet.list_portfolios(), &(&1["id"] == pid))
  end

  test "archive_portfolio on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetArchivePortfolio, %{portfolio_id: "x"})
    assert msg =~ "Unknown portfolio"
  end

  # ── Holdings ──────────────────────────────────────────────────────────────────

  test "add_cash creates a cash holding" do
    pid = portfolio()

    assert {:ok, h} = call_tool(ParqetAddCash, %{portfolio_id: pid, name: "Checking"})
    assert h["kind"] == "cash" and h["name"] == "Checking" and h["currency"] == "EUR"
    assert Enum.any?(Parqet.list_holdings(pid), &(&1["id"] == h["id"]))
  end

  test "add_cash on unknown portfolio errors" do
    assert {:error, msg} = call_tool(ParqetAddCash, %{portfolio_id: "x", name: "C"})
    assert msg =~ "Unknown portfolio"
  end

  test "add_commodity defaults unit/purity and synthesises a name" do
    pid = portfolio()

    assert {:ok, h} =
             call_tool(ParqetAddCommodity, %{portfolio_id: pid, metal: "gold", amount: 100})

    assert h["kind"] == "commodity" and h["metal"] == "gold"
    assert h["commodity_unit"] == "g" and h["commodity_purity"] == 999.9
    assert h["name"] == "Gold 100g"
    assert Enum.any?(Parqet.list_holdings(pid), &(&1["id"] == h["id"]))
  end

  test "add_commodity on unknown portfolio errors" do
    assert {:error, msg} =
             call_tool(ParqetAddCommodity, %{portfolio_id: "x", metal: "gold", amount: 1})

    assert msg =~ "Unknown portfolio"
  end

  test "add_real_estate without purchase records no buy activity" do
    pid = portfolio()

    assert {:ok, %{"holding" => h, "purchase" => nil}} =
             call_tool(ParqetAddRealEstate, %{portfolio_id: pid, name: "Flat"})

    assert h["kind"] == "real_estate"
    assert Parqet.list_activities(%{"portfolio_id" => pid}) == []
  end

  test "add_real_estate with purchase_value seeds a buy activity" do
    pid = portfolio()

    assert {:ok, %{"holding" => h, "purchase" => buy}} =
             call_tool(ParqetAddRealEstate, %{
               portfolio_id: pid,
               name: "Flat",
               purchase_value: 400_000,
               purchase_date: "2026-01-01"
             })

    assert buy["type"] == "buy" and buy["price"] == 400_000 and buy["holding_id"] == h["id"]
  end

  test "add_real_estate requires purchase_date when purchase_value is set" do
    pid = portfolio()

    assert {:error, msg} =
             call_tool(ParqetAddRealEstate, %{
               portfolio_id: pid,
               name: "Flat",
               purchase_value: 400_000
             })

    assert msg =~ "purchase_date is required"
  end

  test "add_real_estate on unknown portfolio errors" do
    assert {:error, msg} = call_tool(ParqetAddRealEstate, %{portfolio_id: "x", name: "F"})
    assert msg =~ "Unknown portfolio"
  end

  test "add_custom with initial_value records the first quote" do
    pid = portfolio()

    assert {:ok, %{"holding" => h, "quote" => q}} =
             call_tool(ParqetAddCustom, %{
               portfolio_id: pid,
               name: "Wine",
               initial_value: 5000,
               date: "2026-02-01"
             })

    assert h["kind"] == "custom" and h["asset_product"] == "other"
    assert q["price"] == 5000
    assert [stored] = Parqet.list_quotes(h["id"])
    assert stored["id"] == q["id"]
  end

  test "add_custom without initial_value has no quote" do
    pid = portfolio()

    assert {:ok, %{"holding" => h, "quote" => nil}} =
             call_tool(ParqetAddCustom, %{portfolio_id: pid, name: "Art"})

    assert Parqet.list_quotes(h["id"]) == []
  end

  test "add_liability links to an asset and records a negative balance" do
    pid = portfolio()
    house = holding(pid, %{"kind" => "real_estate", "name" => "House"})

    assert {:ok, %{"holding" => loan, "balance" => bal, "hint" => _}} =
             call_tool(ParqetAddLiability, %{
               portfolio_id: pid,
               name: "Mortgage",
               linked_holding_id: house["id"],
               principal: 300_000
             })

    assert loan["principal"] == 300_000 and loan["linked_holding_id"] == house["id"]
    assert bal["type"] == "withdrawal"
    assert Parqet.is_liability?(Parqet.get_holding(loan["id"]))
    assert Parqet.cash_balance(Parqet.get_holding(loan["id"])) == -300_000.0
  end

  test "add_liability on unknown portfolio errors" do
    assert {:error, msg} =
             call_tool(ParqetAddLiability, %{portfolio_id: "x", name: "L", principal: 1})

    assert msg =~ "Unknown portfolio"
  end

  test "add_liability rejects an unknown linked_holding_id" do
    pid = portfolio()

    assert {:error, msg} =
             call_tool(ParqetAddLiability, %{
               portfolio_id: pid,
               name: "L",
               principal: 1,
               linked_holding_id: "ghost"
             })

    assert msg =~ "Unknown linked_holding_id"
  end

  test "add_liability rejects a link in a different portfolio" do
    pid = portfolio("A")
    other = portfolio("B")
    elsewhere = holding(other, %{"kind" => "real_estate", "name" => "Other"})

    assert {:error, msg} =
             call_tool(ParqetAddLiability, %{
               portfolio_id: pid,
               name: "L",
               principal: 1,
               linked_holding_id: elsewhere["id"]
             })

    assert msg =~ "different portfolio"
  end

  test "add_liability rejects linking to another liability" do
    pid = portfolio()
    debt = holding(pid, %{"kind" => "cash", "name" => "Loan", "principal" => 100})

    assert {:error, msg} =
             call_tool(ParqetAddLiability, %{
               portfolio_id: pid,
               name: "L2",
               principal: 1,
               linked_holding_id: debt["id"]
             })

    assert msg =~ "is itself a liability"
  end

  test "list_holdings returns the portfolio's holdings" do
    pid = portfolio()
    holding(pid, %{"kind" => "cash", "name" => "Wallet"})

    assert {:ok, %{"holdings" => [h]}} = call_tool(ParqetListHoldings, %{portfolio_id: pid})
    assert h["name"] == "Wallet"
  end

  test "update_holding renames and persists" do
    pid = portfolio()
    h = holding(pid, %{"kind" => "cash", "name" => "Old"})

    assert {:ok, %{"updated" => updated}} =
             call_tool(ParqetUpdateHolding, %{id: h["id"], name: "New"})

    assert updated["name"] == "New"
    assert Parqet.get_holding(h["id"])["name"] == "New"
  end

  test "update_holding on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetUpdateHolding, %{id: "x", name: "N"})
    assert msg =~ "Unknown holding"
  end

  test "update_holding rejects linking a holding to itself" do
    pid = portfolio()
    h = holding(pid, %{"kind" => "cash", "name" => "Self"})

    assert {:error, msg} =
             call_tool(ParqetUpdateHolding, %{id: h["id"], linked_holding_id: h["id"]})

    assert msg =~ "cannot be linked to itself"
  end

  test "archive_holding previews, warns about secured liabilities, then archives" do
    pid = portfolio()
    house = holding(pid, %{"kind" => "real_estate", "name" => "House"})

    holding(pid, %{
      "kind" => "cash",
      "name" => "Mortgage",
      "linked_holding_id" => house["id"],
      "principal" => 100
    })

    assert {:ok, %{"preview" => preview, "warnings" => warnings}} =
             call_tool(ParqetArchiveHolding, %{id: house["id"]})

    assert preview["id"] == house["id"]
    assert [warning] = warnings
    assert warning =~ "secures"

    assert {:ok, %{"archived" => archived}} =
             call_tool(ParqetArchiveHolding, %{id: house["id"], confirm: true})

    assert archived == house["id"]
    refute Enum.any?(Parqet.list_holdings(pid), &(&1["id"] == house["id"]))
  end

  test "archive_holding on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetArchiveHolding, %{id: "x"})
    assert msg =~ "Unknown holding"
  end

  test "holding_equity returns the portfolio equity report" do
    pid = portfolio()

    assert {:ok, report} = call_tool(ParqetHoldingEquity, %{portfolio_id: pid})
    assert report["portfolio_id"] == pid
    assert is_list(report["objects"])
  end

  test "holding_equity on unknown portfolio errors" do
    assert {:error, msg} = call_tool(ParqetHoldingEquity, %{portfolio_id: "x"})
    assert msg =~ "Unknown portfolio"
  end

  # ── Activities ────────────────────────────────────────────────────────────────

  test "add_activity records a transaction" do
    pid = portfolio()

    assert {:ok, act} =
             call_tool(ParqetAddActivity, %{
               portfolio_id: pid,
               type: "buy",
               datetime: "2026-01-02T10:00:00Z",
               shares: 10,
               price: 100,
               isin: "DE0007164600"
             })

    assert act["type"] == "buy" and act["voided"] == 0
    assert act["asset_identifier_type"] == "isin"
    assert length(Parqet.list_activities(%{"portfolio_id" => pid})) == 1
  end

  test "add_activity on unknown portfolio errors" do
    assert {:error, msg} =
             call_tool(ParqetAddActivity, %{
               portfolio_id: "x",
               type: "buy",
               datetime: "2026-01-01"
             })

    assert msg =~ "Unknown portfolio"
  end

  test "add_activities bulk-loads a portfolio" do
    pid = portfolio()

    assert {:ok, %{"count" => 2, "activities" => acts}} =
             call_tool(ParqetAddActivities, %{
               portfolio_id: pid,
               activities: [
                 %{"type" => "buy", "datetime" => "2026-01-01T00:00:00Z", "isin" => "DE1"},
                 %{"type" => "sell", "datetime" => "2026-02-01T00:00:00Z", "isin" => "DE2"}
               ]
             })

    assert length(acts) == 2
    assert length(Parqet.list_activities(%{"portfolio_id" => pid})) == 2
  end

  test "add_activities rejects an empty array" do
    pid = portfolio()

    assert {:error, msg} =
             call_tool(ParqetAddActivities, %{portfolio_id: pid, activities: []})

    assert msg =~ "non-empty array"
  end

  test "add_activities on unknown portfolio errors" do
    assert {:error, msg} =
             call_tool(ParqetAddActivities, %{portfolio_id: "x", activities: [%{"type" => "buy"}]})

    assert msg =~ "Unknown portfolio"
  end

  test "log_rental_income books a dividend on the holding" do
    pid = portfolio()
    flat = holding(pid, %{"kind" => "real_estate", "name" => "Rented"})

    assert {:ok, act} =
             call_tool(ParqetLogRentalIncome, %{
               holding_id: flat["id"],
               amount: 1500,
               datetime: "2026-03-01"
             })

    assert act["type"] == "dividend" and act["price"] == 1500
    assert act["holding_id"] == flat["id"]
  end

  test "log_rental_income on unknown holding errors" do
    assert {:error, msg} =
             call_tool(ParqetLogRentalIncome, %{
               holding_id: "x",
               amount: 1,
               datetime: "2026-01-01"
             })

    assert msg =~ "Unknown holding"
  end

  test "list_activities filters by type" do
    pid = portfolio()

    Parqet.create_activity(%{
      "portfolio_id" => pid,
      "type" => "buy",
      "datetime" => "2026-01-01",
      "isin" => "DE1"
    })

    Parqet.create_activity(%{
      "portfolio_id" => pid,
      "type" => "sell",
      "datetime" => "2026-02-01",
      "isin" => "DE2"
    })

    assert {:ok, %{"activities" => acts}} =
             call_tool(ParqetListActivities, %{portfolio_id: pid, type: "buy"})

    assert [%{"type" => "buy"}] = acts
  end

  test "update_activity edits a field" do
    pid = portfolio()

    act =
      Parqet.create_activity(%{
        "portfolio_id" => pid,
        "type" => "buy",
        "datetime" => "2026-01-01",
        "price" => 100,
        "isin" => "DE1"
      })

    assert {:ok, %{"updated" => updated}} =
             call_tool(ParqetUpdateActivity, %{id: act["id"], price: 110})

    assert updated["price"] == 110
  end

  test "update_activity on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetUpdateActivity, %{id: "x", price: 1})
    assert msg =~ "Unknown activity"
  end

  test "delete_activity previews, then voids with confirm" do
    pid = portfolio()

    act =
      Parqet.create_activity(%{
        "portfolio_id" => pid,
        "type" => "buy",
        "datetime" => "2026-01-01",
        "isin" => "DE1"
      })

    assert {:ok, %{"preview" => preview}} = call_tool(ParqetDeleteActivity, %{id: act["id"]})
    assert preview["id"] == act["id"]
    assert length(Parqet.list_activities(%{"portfolio_id" => pid})) == 1

    assert {:ok, %{"voided" => voided}} =
             call_tool(ParqetDeleteActivity, %{id: act["id"], confirm: true})

    assert voided == act["id"]
    assert Parqet.list_activities(%{"portfolio_id" => pid}) == []
  end

  test "delete_activity on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetDeleteActivity, %{id: "x"})
    assert msg =~ "Unknown activity"
  end

  # ── Quotes / revaluation ──────────────────────────────────────────────────────

  test "revalue_holding records a quote for a revaluable kind" do
    pid = portfolio()
    h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

    assert {:ok, q} =
             call_tool(ParqetRevalueHolding, %{
               holding_id: h["id"],
               value: 1234,
               datetime: "2026-04-01"
             })

    assert q["price"] == 1234 and q["datetime"] == "2026-04-01T00:00:00Z"
    assert [stored] = Parqet.list_quotes(h["id"])
    assert stored["id"] == q["id"]
  end

  test "revalue_holding rejects non-revaluable kinds" do
    pid = portfolio()
    cash = holding(pid, %{"kind" => "cash", "name" => "Wallet"})

    assert {:error, msg} =
             call_tool(ParqetRevalueHolding, %{
               holding_id: cash["id"],
               value: 1,
               datetime: "2026-01-01"
             })

    assert msg =~ "only applies to real_estate/custom/commodity"
  end

  test "revalue_holding on unknown holding errors" do
    assert {:error, msg} =
             call_tool(ParqetRevalueHolding, %{holding_id: "x", value: 1, datetime: "2026-01-01"})

    assert msg =~ "Unknown holding"
  end

  test "list_quotes returns a holding's valuation history" do
    pid = portfolio()
    h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

    Parqet.create_quote(%{
      "holding_id" => h["id"],
      "datetime" => "2026-01-01",
      "price" => 500,
      "currency" => "EUR"
    })

    assert {:ok, %{"quotes" => [q]}} = call_tool(ParqetListQuotes, %{holding_id: h["id"]})
    assert q["price"] == 500
  end

  test "void_quote previews, then voids with confirm" do
    pid = portfolio()
    h = holding(pid, %{"kind" => "custom", "name" => "Fund"})

    q =
      Parqet.create_quote(%{
        "holding_id" => h["id"],
        "datetime" => "2026-01-01",
        "price" => 500,
        "currency" => "EUR"
      })

    assert {:ok, %{"preview" => preview}} = call_tool(ParqetVoidQuote, %{id: q["id"]})
    assert preview["id"] == q["id"]

    assert {:ok, %{"voided" => voided}} =
             call_tool(ParqetVoidQuote, %{id: q["id"], confirm: true})

    assert voided == q["id"]
    assert Parqet.list_quotes(h["id"]) == []
  end

  test "void_quote on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetVoidQuote, %{id: "x"})
    assert msg =~ "Unknown quote"
  end

  # ── Recurring rent ────────────────────────────────────────────────────────────

  test "create_rent_schedule backfills past rent" do
    pid = portfolio()
    flat = holding(pid, %{"kind" => "real_estate", "name" => "Rented"})

    assert {:ok, %{"schedule" => sched, "backfilled_periods" => posted}} =
             call_tool(ParqetCreateRentSchedule, %{
               holding_id: flat["id"],
               amount: 1500,
               start_date: "2026-01-01"
             })

    assert sched["amount"] == 1500 and sched["status"] == "active"
    assert is_integer(posted) and posted > 0

    assert Enum.any?(
             Parqet.list_activities(%{"portfolio_id" => pid}),
             &(&1["type"] == "dividend")
           )
  end

  test "create_rent_schedule rejects non-rentable kinds" do
    pid = portfolio()
    metal = holding(pid, %{"kind" => "commodity", "name" => "Gold"})

    assert {:error, msg} =
             call_tool(ParqetCreateRentSchedule, %{
               holding_id: metal["id"],
               amount: 100,
               start_date: "2026-01-01"
             })

    assert msg =~ "Rent schedules apply to real_estate/custom"
  end

  test "create_rent_schedule on unknown holding errors" do
    assert {:error, msg} =
             call_tool(ParqetCreateRentSchedule, %{
               holding_id: "x",
               amount: 1,
               start_date: "2026-01-01"
             })

    assert msg =~ "Unknown holding"
  end

  test "list_rent_schedules returns schedules for a holding" do
    pid = portfolio()
    flat = holding(pid, %{"kind" => "real_estate", "name" => "Rented"})

    Parqet.create_rent_schedule(%{
      "portfolio_id" => pid,
      "holding_id" => flat["id"],
      "amount" => 1200,
      "currency" => "EUR",
      "start_date" => "2026-01-01"
    })

    assert {:ok, %{"schedules" => [s]}} =
             call_tool(ParqetListRentSchedules, %{holding_id: flat["id"]})

    assert s["amount"] == 1200
  end

  test "update_rent_schedule edits the rule" do
    pid = portfolio()
    flat = holding(pid, %{"kind" => "real_estate", "name" => "Rented"})

    sched =
      Parqet.create_rent_schedule(%{
        "portfolio_id" => pid,
        "holding_id" => flat["id"],
        "amount" => 1200,
        "currency" => "EUR",
        "start_date" => "2026-01-01"
      })

    assert {:ok, %{"updated" => updated}} =
             call_tool(ParqetUpdateRentSchedule, %{
               id: sched["id"],
               amount: 1300,
               status: "paused"
             })

    assert updated["amount"] == 1300 and updated["status"] == "paused"
  end

  test "update_rent_schedule on unknown id errors" do
    assert {:error, msg} = call_tool(ParqetUpdateRentSchedule, %{id: "x", amount: 1})
    assert msg =~ "Unknown rent schedule"
  end

  test "materialize_rent posts due rent across schedules" do
    pid = portfolio()
    flat = holding(pid, %{"kind" => "real_estate", "name" => "Rented"})

    Parqet.create_rent_schedule(%{
      "portfolio_id" => pid,
      "holding_id" => flat["id"],
      "amount" => 1000,
      "currency" => "EUR",
      "start_date" => "2026-01-01"
    })

    assert {:ok, result} = call_tool(ParqetMaterializeRent, %{})
    assert result["schedules"] >= 1 and result["posted"] > 0
    assert pid in result["affected_portfolios"]
  end

  # ── Sync log / orphan worklist / diagnostics ──────────────────────────────────

  test "get_sync_status returns a (possibly empty) log" do
    assert {:ok, %{"log" => log}} = call_tool(ParqetGetSyncStatus, %{})
    assert is_list(log)
  end

  test "list_stale_parqet_views returns a count and rows" do
    assert {:ok, %{"count" => 0, "stale" => []}} = call_tool(ParqetListStaleViews, %{})
  end

  test "mark_parqet_view_deleted marks a tracked view and errors on unknown" do
    pid = portfolio()
    Parqet.record_parqet_view(pid, "parqet-123")

    assert {:ok, %{"marked" => "parqet-123"}} =
             call_tool(ParqetMarkViewDeleted, %{parqet_portfolio_id: "parqet-123"})

    assert {:error, msg} = call_tool(ParqetMarkViewDeleted, %{parqet_portfolio_id: "ghost"})
    assert msg =~ "No tracked Parqet view"
  end

  test "status reports local counts" do
    portfolio()
    assert {:ok, status} = call_tool(ParqetStatus, %{})
    assert status["version"] == "0.2.0"
    assert status["counts"]["portfolios"] == 1
  end

  test "help returns a usage guide" do
    assert {:ok, %{"help" => help}} = call_tool(ParqetHelp, %{})
    assert help =~ "parqet"
  end
end
