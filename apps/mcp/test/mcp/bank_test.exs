defmodule Mcp.BankTest do
  @moduledoc "Bank foundation: local reads + curation over the cache (no Enable Banking calls)."
  use ExUnit.Case, async: false

  alias Mcp.Bank
  alias Mcp.Repos.Bank, as: Repo

  alias Mcp.Bank.{
    Account,
    BalanceHistory,
    CategoryRule,
    Nudge,
    Session,
    Transaction,
    TransactionCategory
  }

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "health is fail-closed and read-only on an empty cache" do
    h = Bank.health()
    assert h["status"] == "ok"
    assert h["eb_configured"] == false
    assert h["accounts"] == 0
    assert h["transactions"] == 0
  end

  describe "categories" do
    test "create, list, reject duplicates + bad kind, delete with cascade" do
      assert {:ok, %{"id" => id, "name" => "Groceries"}} =
               Bank.create_category("Groceries", "expense")

      assert %{"categories" => [%{"name" => "Groceries"}]} = Bank.list_categories()

      # case-insensitive uniqueness
      assert {:error, msg} = Bank.create_category("groceries", "expense")
      assert msg =~ "already exists"

      assert {:error, kmsg} = Bank.create_category("Travel", "bogus")
      assert kmsg =~ "expense"

      # a rule + a manual assignment hang off the category; delete cascades both.
      seed_account()
      seed_transaction("acc-1", "e1")

      Repo.insert!(%CategoryRule{
        category_id: id,
        priority: 100,
        match_field: "any",
        match_type: "contains",
        pattern: "x",
        enabled: 1,
        created_at: "t"
      })

      Repo.insert!(%TransactionCategory{
        account_uid: "acc-1",
        entry_reference: "e1",
        category_id: id,
        source: "manual",
        assigned_at: "t"
      })

      assert {:ok, %{"deleted" => ^id}} = Bank.delete_category(id)
      assert Bank.list_categories() == %{"categories" => []}
      assert Repo.aggregate(CategoryRule, :count, :id) == 0
      assert Repo.aggregate(TransactionCategory, :count, :account_uid) == 0
    end
  end

  describe "accounts + transactions" do
    test "list accounts, relabel, list transactions with bounds + limit" do
      seed_account()

      seed_transaction("acc-1", "e1",
        booking_date: "2026-06-01",
        amount_cents: -500,
        creditor_name: "Shop"
      )

      seed_transaction("acc-1", "e2",
        booking_date: "2026-06-10",
        amount_cents: 1200,
        debtor_name: "Employer"
      )

      seed_transaction("acc-1", "e3",
        booking_date: "2026-06-20",
        amount_cents: -250,
        creditor_name: "Cafe"
      )

      assert %{"accounts" => [%{"uid" => "acc-1", "name" => "Checking"}]} = Bank.list_accounts()

      assert {:ok, %{"label" => "Main"}} = Bank.set_account_label("acc-1", "Main")
      assert {:error, _} = Bank.set_account_label("nope", "x")

      assert {:ok, %{"transactions" => all}} = Bank.list_transactions(%{"account_uid" => "acc-1"})
      assert length(all) == 3
      # newest first
      assert hd(all)["booking_date"] == "2026-06-20"

      assert {:ok, %{"transactions" => windowed}} =
               Bank.list_transactions(%{
                 "account_uid" => "acc-1",
                 "from" => "2026-06-05",
                 "to" => "2026-06-15"
               })

      assert length(windowed) == 1
      assert hd(windowed)["counterparty"] == "Employer"

      assert {:ok, %{"transactions" => [_one]}} =
               Bank.list_transactions(%{"account_uid" => "acc-1", "limit" => 1})

      assert {:error, msg} = Bank.list_transactions(%{})
      assert msg =~ "account_uid is required"
    end

    test "raw_json is never exposed in a transaction view" do
      seed_account()
      seed_transaction("acc-1", "e1")
      {:ok, %{"transactions" => [t]}} = Bank.list_transactions(%{"account_uid" => "acc-1"})
      refute Map.has_key?(t, "raw_json")
    end
  end

  test "latest_balances returns the newest snapshot per balance type" do
    seed_account()

    Repo.insert!(%BalanceHistory{
      account_uid: "acc-1",
      snapshot_at: "2026-06-01T08:00:00Z",
      balance_type: "closingBooked",
      amount_cents: 1000,
      currency: "EUR"
    })

    Repo.insert!(%BalanceHistory{
      account_uid: "acc-1",
      snapshot_at: "2026-06-02T08:00:00Z",
      balance_type: "closingBooked",
      amount_cents: 1500,
      currency: "EUR"
    })

    Repo.insert!(%BalanceHistory{
      account_uid: "acc-1",
      snapshot_at: "2026-06-02T08:00:00Z",
      balance_type: "expected",
      amount_cents: 1400,
      currency: "EUR"
    })

    assert {:ok, %{"balances" => bals}} = Bank.latest_balances("acc-1")
    by_type = Map.new(bals, &{&1["balance_type"], &1["amount_cents"]})
    assert by_type["closingBooked"] == 1500
    assert by_type["expected"] == 1400
  end

  test "nudges list + ack" do
    Repo.insert!(%Nudge{
      kind: "session_expiring_soon",
      payload_json: ~s({"days":3}),
      created_at: "2026-06-20"
    })

    assert %{
             "nudges" => [
               %{"id" => id, "kind" => "session_expiring_soon", "payload" => %{"days" => 3}}
             ]
           } = Bank.list_nudges()

    assert {:ok, %{"acknowledged" => ^id}} = Bank.ack_nudge(id)
    assert Bank.list_nudges() == %{"nudges" => []}
  end

  describe "list_transactions_range" do
    test "one query across all accounts: inclusive bounds, per-account-PER-DAY cap, no raw_json" do
      seed_account()

      Repo.insert!(%Account{
        uid: "acc-2",
        session_id: "sess-1",
        name: "Savings",
        currency: "EUR"
      })

      seed_transaction("acc-1", "r1", booking_date: "2026-06-01")
      seed_transaction("acc-1", "r2", booking_date: "2026-06-02")
      seed_transaction("acc-1", "r3", booking_date: "2026-06-02")
      seed_transaction("acc-2", "r4", booking_date: "2026-06-02")
      # outside the range: must not appear
      seed_transaction("acc-1", "r5", booking_date: "2026-06-03")

      %{"transactions" => txns} = Bank.list_transactions_range("2026-06-01", "2026-06-02")

      assert txns |> Enum.map(& &1["entry_reference"]) |> Enum.sort() == ["r1", "r2", "r3", "r4"]
      assert Enum.all?(txns, &(&1["account_uid"] in ["acc-1", "acc-2"]))
      refute Enum.any?(txns, &Map.has_key?(&1, "raw_json"))

      # newest booking date first
      assert txns |> Enum.map(& &1["booking_date"]) |> Enum.dedup() ==
               ["2026-06-02", "2026-06-01"]

      # the cap applies per account per booking date, never per range: acc-1
      # keeps one of its two 06-02 rows, while r1 (06-01) and r4 (acc-2) stay.
      %{"transactions" => capped} = Bank.list_transactions_range("2026-06-01", "2026-06-02", 1)
      refs = Enum.map(capped, & &1["entry_reference"])
      assert length(refs) == 3
      assert "r1" in refs
      assert "r4" in refs
      assert Enum.count(refs, &(&1 in ["r2", "r3"])) == 1
    end
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp seed_account do
    Repo.insert!(%Session{
      session_id: "sess-1",
      aspsp_name: "Test Bank",
      aspsp_country: "DE",
      psu_type: "personal",
      created_at: "2026-06-01",
      status: "active"
    })

    Repo.insert!(%Account{
      uid: "acc-1",
      session_id: "sess-1",
      name: "Checking",
      currency: "EUR",
      iban: "DE00"
    })
  end

  defp seed_transaction(uid, ref, opts \\ []) do
    Repo.insert!(%Transaction{
      account_uid: uid,
      entry_reference: ref,
      booking_date: Keyword.get(opts, :booking_date, "2026-06-01"),
      amount_cents: Keyword.get(opts, :amount_cents, -100),
      currency: "EUR",
      status: "BOOK",
      creditor_name: Keyword.get(opts, :creditor_name),
      debtor_name: Keyword.get(opts, :debtor_name),
      raw_json: ~s({"x":1}),
      fetched_at: "2026-06-21T00:00:00Z"
    })
  end
end
