defmodule Mcp.Bank.ReportsTest do
  @moduledoc "Bank reports: SQL aggregation with the multi-currency invariant."
  use ExUnit.Case, async: false

  alias Mcp.Bank.Reports
  alias Mcp.Repos.Bank, as: Repo
  alias Mcp.Bank.{Account, Category, Session, Transaction, TransactionCategory}

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    seed()
    :ok
  end

  test "summary never sums across currencies" do
    %{"by_currency" => rows} = Reports.summary(%{})
    by = Map.new(rows, &{&1["currency"], &1})
    # EUR: +2000 (Employer) -300 (Shop) -500x3 (Rent) = 200
    assert by["EUR"]["net"] == 200
    assert by["EUR"]["inflow"] == 2000
    assert by["EUR"]["outflow"] == -1800
    assert by["CHF"]["net"] == -1000
    assert by["CHF"]["outflow"] == -1000
    # EUR and CHF are distinct buckets — never summed together
    assert map_size(by) == 2
  end

  test "by_month buckets per (month, currency)" do
    %{"by_month" => rows} = Reports.by_month(%{})
    keys = Enum.map(rows, &{&1["month"], &1["currency"]}) |> Enum.sort()
    assert {"2026-05", "EUR"} in keys
    assert {"2026-06", "EUR"} in keys
    assert {"2026-06", "CHF"} in keys
  end

  test "by_counterparty ranks outflows per currency" do
    %{"counterparties" => rows} = Reports.by_counterparty(%{"direction" => "out"})
    cps = Enum.map(rows, & &1["counterparty"])
    assert "Rent Co" in cps
    assert "Shop" in cps
    # an inflow-only counterparty (Employer) is not in the outflow report
    refute "Employer" in cps
  end

  test "by_category includes an (uncategorized) bucket" do
    %{"by_category" => rows} = Reports.by_category(%{})
    cats = Enum.map(rows, & &1["category"])
    assert "Rent" in cats
    assert "(uncategorized)" in cats
  end

  test "suggest_rules surfaces top uncategorized counterparties" do
    %{"suggestions" => rows} = Reports.suggest_rules(%{"direction" => "out"})
    cps = Enum.map(rows, & &1["counterparty"])
    # Rent Co is categorized, so it should NOT be suggested; Shop is uncategorized.
    assert "Shop" in cps
    refute "Rent Co" in cps
  end

  test "recurring detects a monthly stream" do
    # three monthly rent payments seeded -> a monthly cadence stream.
    %{"recurring" => streams} = Reports.recurring(%{"direction" => "out"})
    rent = Enum.find(streams, &(&1["counterparty"] == "Rent Co"))
    assert rent
    assert rent["cadence"] == "monthly"
    assert rent["occurrences"] == 3
  end

  defp seed do
    Repo.insert!(%Session{
      session_id: "s1",
      aspsp_name: "B",
      aspsp_country: "DE",
      psu_type: "personal",
      created_at: "2026-05-01",
      status: "active"
    })

    Repo.insert!(%Account{uid: "a1", session_id: "s1", name: "Checking", currency: "EUR"})

    cat = Repo.insert!(%Category{name: "Rent", kind: "expense", created_at: "t"})

    # EUR: one inflow (Employer), one Shop outflow, three monthly Rent Co outflows.
    tx("a1", "e1", "2026-06-10", 2000, "EUR", debtor_name: "Employer")
    tx("a1", "e2", "2026-06-12", -300, "EUR", creditor_name: "Shop")
    tx("a1", "r1", "2026-04-01", -500, "EUR", creditor_name: "Rent Co")
    tx("a1", "r2", "2026-05-01", -500, "EUR", creditor_name: "Rent Co")
    tx("a1", "r3", "2026-06-01", -500, "EUR", creditor_name: "Rent Co")
    # CHF: one outflow (distinct currency bucket).
    tx("a1", "c1", "2026-06-05", -1000, "CHF", creditor_name: "Swiss Shop")

    # categorize the three Rent Co payments
    for ref <- ~w(r1 r2 r3) do
      Repo.insert!(%TransactionCategory{
        account_uid: "a1",
        entry_reference: ref,
        category_id: cat.id,
        source: "rule",
        assigned_at: "t"
      })
    end
  end

  defp tx(uid, ref, date, cents, ccy, opts) do
    Repo.insert!(%Transaction{
      account_uid: uid,
      entry_reference: ref,
      booking_date: date,
      amount_cents: cents,
      currency: ccy,
      status: "BOOK",
      creditor_name: opts[:creditor_name],
      debtor_name: opts[:debtor_name],
      raw_json: "{}",
      fetched_at: "t"
    })
  end
end
