defmodule Mcp.ParqetTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Parqet, as: Repo
  alias Mcp.Parqet

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "external_id is deterministic and JS-Number compatible" do
    a = Parqet.external_id("act", ["pf1", "buy", "2026-01-01", 1, 0, "EUR", "DE000"])
    b = Parqet.external_id("act", ["pf1", "buy", "2026-01-01", 1, 0, "EUR", "DE000"])
    assert a == b
    assert String.starts_with?(a, "pmcp_act_")
    # integral float renders like JS String(1.0) === "1": same hash as the integer 1
    assert Parqet.external_id("x", [1]) == Parqet.external_id("x", [1.0])
    assert Parqet.external_id("x", [1.5]) != Parqet.external_id("x", [1])
  end

  test "portfolio + activity lifecycle, dedup, and archive" do
    pf = Parqet.create_portfolio("Brokerage", "EUR")
    assert pf["name"] == "Brokerage"
    assert pf["base_currency"] == "EUR"
    assert Parqet.get_portfolio(pf["id"])["id"] == pf["id"]
    assert Enum.map(Parqet.list_portfolios(), & &1["id"]) == [pf["id"]]

    a1 =
      Parqet.create_activity(%{
        "portfolio_id" => pf["id"],
        "type" => "buy",
        "datetime" => "2026-01-02T10:00:00Z",
        "shares" => 10,
        "price" => 100.0,
        "isin" => "DE0007164600"
      })

    assert a1["asset_identifier_type"] == "isin"
    assert a1["voided"] == 0

    # identical content -> ON CONFLICT DO NOTHING -> same row id back
    a2 =
      Parqet.create_activity(%{
        "portfolio_id" => pf["id"],
        "type" => "buy",
        "datetime" => "2026-01-02T10:00:00Z",
        "shares" => 10,
        "price" => 100.0,
        "isin" => "DE0007164600"
      })

    assert a2["id"] == a1["id"]
    assert length(Parqet.list_activities(%{"portfolio_id" => pf["id"]})) == 1

    # update resets pushed state; void removes from default listing
    updated = Parqet.update_activity(a1["id"], %{"price" => 110.0})
    assert updated["price"] == 110.0
    assert Parqet.void_activity(a1["id"])
    assert Parqet.list_activities(%{"portfolio_id" => pf["id"]}) == []

    assert length(Parqet.list_activities(%{"portfolio_id" => pf["id"], "include_voided" => true})) ==
             1

    Parqet.archive_portfolio(pf["id"])
    assert Parqet.list_portfolios() == []
    assert length(Parqet.list_portfolios(true)) == 1
  end

  test "quote normalization snaps to start-of-day and upserts per (holding, day)" do
    pf = Parqet.create_portfolio("RE", "EUR")

    h =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "custom",
        "name" => "Fund",
        "currency" => "EUR"
      })

    assert Parqet.normalize_quote_datetime("2026-03-15T14:30:00Z") == "2026-03-15T00:00:00Z"
    assert_raise ArgumentError, fn -> Parqet.normalize_quote_datetime("nonsense") end

    q1 =
      Parqet.create_quote(%{
        "holding_id" => h["id"],
        "datetime" => "2026-03-15",
        "price" => 1000.0,
        "currency" => "EUR"
      })

    assert q1["datetime"] == "2026-03-15T00:00:00Z"
    # same calendar day -> upsert (price replaced), not a second row
    q2 =
      Parqet.create_quote(%{
        "holding_id" => h["id"],
        "datetime" => "2026-03-15T23:00:00Z",
        "price" => 1200.0,
        "currency" => "EUR"
      })

    assert q2["price"] == 1200.0
    assert length(Parqet.list_quotes(h["id"])) == 1
  end

  test "liability coupling: holding_equity reports per-object equity and LTV" do
    pf = Parqet.create_portfolio("Property", "EUR")

    house =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "real_estate",
        "name" => "Flat",
        "currency" => "EUR"
      })

    # appraise the flat at 400k
    Parqet.create_quote(%{
      "holding_id" => house["id"],
      "datetime" => "2026-01-01",
      "price" => 400_000.0,
      "currency" => "EUR"
    })

    # mortgage of 300k secured against the flat (cash holding, negative balance)
    loan =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "cash",
        "name" => "Mortgage",
        "currency" => "EUR",
        "linked_holding_id" => house["id"],
        "principal" => 300_000.0
      })

    Parqet.create_activity(%{
      "portfolio_id" => pf["id"],
      "holding_id" => loan["id"],
      "type" => "withdrawal",
      "datetime" => "2026-01-01T00:00:00Z",
      "shares" => 300_000.0,
      "price" => 1,
      "currency" => "EUR"
    })

    assert Parqet.is_liability?(loan)
    assert Parqet.cash_balance(loan) == -300_000.0

    # pay down 50k
    Parqet.create_activity(%{
      "portfolio_id" => pf["id"],
      "holding_id" => loan["id"],
      "type" => "deposit",
      "datetime" => "2026-02-01T00:00:00Z",
      "shares" => 50_000.0,
      "price" => 1,
      "currency" => "EUR"
    })

    report = Parqet.compute_holding_equity(pf["id"])
    [obj] = report["objects"]
    assert obj["asset_value"] == 400_000.0
    assert obj["total_debt"] == 250_000.0
    assert obj["equity"] == 150_000.0
    assert_in_delta obj["ltv"], 0.625, 0.0001
    assert report["portfolio_net_equity"] == 150_000.0

    # annotate surfaces outstanding_balance distinct from principal
    ann = Parqet.annotate_holding(loan)
    assert ann["outstanding_balance"] == 250_000.0
    assert ann["principal"] == 300_000.0
  end

  test "rent schedule materializes back-rent through today and is idempotent" do
    pf = Parqet.create_portfolio("Rental", "EUR")

    flat =
      Parqet.create_holding(%{
        "portfolio_id" => pf["id"],
        "kind" => "real_estate",
        "name" => "Rented flat",
        "currency" => "EUR"
      })

    sched =
      Parqet.create_rent_schedule(%{
        "portfolio_id" => pf["id"],
        "holding_id" => flat["id"],
        "amount" => 1500.0,
        "currency" => "EUR",
        "day_of_month" => 1,
        # plain date (not a full datetime) — the shape real callers send
        "start_date" => "2026-01-01",
        "income_type" => "dividend",
        "description" => "Rent"
      })

    # fixed "now" -> deterministic period count (Jan..Apr inclusive = 4)
    now = ~U[2026-04-15 12:00:00Z]
    res = Parqet.materialize_schedule(sched, now)
    assert res["posted"] == 4
    assert res["periods"] == ["2026-01", "2026-02", "2026-03", "2026-04"]

    posted = Parqet.list_activities(%{"portfolio_id" => pf["id"], "holding_id" => flat["id"]})
    assert length(posted) == 4
    assert Enum.all?(posted, &(&1["type"] == "dividend" and &1["price"] == 1500.0))

    # re-run is a no-op (idempotent on holding+period)
    res2 = Parqet.materialize_schedule(sched, now)
    assert res2["posted"] == 0

    assert length(
             Parqet.list_activities(%{"portfolio_id" => pf["id"], "holding_id" => flat["id"]})
           ) == 4

    # paused schedule posts nothing
    paused = Map.put(sched, "status", "paused")
    assert Parqet.materialize_schedule(paused, now) == %{"posted" => 0, "periods" => []}
  end
end
