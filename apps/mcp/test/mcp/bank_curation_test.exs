defmodule Mcp.Bank.CurationTest do
  @moduledoc "Bank categorization rules + merchant aliases + matching (regex disabled)."
  use ExUnit.Case, async: false

  alias Mcp.Bank.Curation
  alias Mcp.Repos.Bank, as: Repo
  alias Mcp.Bank.{Account, Category, Session, Transaction, TransactionCategory}

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    seed()
    :ok
  end

  describe "category rules" do
    test "a contains rule categorizes matching transactions on creation" do
      cat = category("Groceries")

      assert {:ok, %{"recategorized" => n}} =
               Curation.add_category_rule(%{
                 "category_id" => cat.id,
                 "match_field" => "counterparty",
                 "match_type" => "contains",
                 "pattern" => "GROCER"
               })

      assert n >= 1
      assert assigned_category("a1", "e_grocer") == cat.id
      # a non-matching transaction stays uncategorized
      assert assigned_category("a1", "e_acme") == nil
    end

    test "regex match_type is rejected (re2 build gate)" do
      cat = category("X")

      assert {:error, msg} =
               Curation.add_category_rule(%{
                 "category_id" => cat.id,
                 "match_field" => "any",
                 "match_type" => "regex",
                 "pattern" => ".*"
               })

      assert msg =~ "not enabled"
    end

    test "manual assignment survives recategorize" do
      groceries = category("Groceries")
      other = category("Other")

      assert {:ok, _} = Curation.set_transaction_category("a1", "e_grocer", other.id)
      # a rule that WOULD match e_grocer...
      Curation.add_category_rule(%{
        "category_id" => groceries.id,
        "match_field" => "counterparty",
        "match_type" => "contains",
        "pattern" => "GROCER"
      })

      Curation.recategorize(%{})
      # ...does not override the manual pin
      assert assigned_category("a1", "e_grocer") == other.id
      assert source("a1", "e_grocer") == "manual"
    end

    test "deleting a rule clears its assignments" do
      cat = category("Groceries")

      {:ok, %{"rule" => %{"id" => rid}}} =
        Curation.add_category_rule(%{
          "category_id" => cat.id,
          "match_field" => "counterparty",
          "match_type" => "contains",
          "pattern" => "GROCER"
        })

      assert assigned_category("a1", "e_grocer") == cat.id
      assert {:ok, _} = Curation.delete_category_rule(rid)
      assert assigned_category("a1", "e_grocer") == nil
    end
  end

  describe "merchant aliases" do
    test "an alias collapses raw spellings; base-normalizes otherwise" do
      assert {:ok, _} =
               Curation.add_merchant_alias(%{
                 "match_type" => "contains",
                 "pattern" => "ACME",
                 "canonical" => "Acme"
               })

      assert merchant("a1", "e_acme") == "Acme"
      # no alias matched GROCER -> conservative base normalization (lowercased)
      assert merchant("a1", "e_grocer") == "grocer says thanks"
    end

    test "a too-short contains alias is rejected" do
      assert {:error, msg} =
               Curation.add_merchant_alias(%{
                 "match_type" => "contains",
                 "pattern" => "ab",
                 "canonical" => "X"
               })

      assert msg =~ "at least 4"
    end

    test "regex alias is rejected (re2 gate)" do
      assert {:error, msg} =
               Curation.add_merchant_alias(%{
                 "match_type" => "regex",
                 "pattern" => "acm.*",
                 "canonical" => "Acme"
               })

      assert msg =~ "not enabled"
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp category(name), do: Repo.insert!(%Category{name: name, kind: "expense", created_at: "t"})

  defp assigned_category(uid, ref) do
    case Repo.get_by(TransactionCategory, account_uid: uid, entry_reference: ref) do
      nil -> nil
      tc -> tc.category_id
    end
  end

  defp source(uid, ref),
    do: Repo.get_by(TransactionCategory, account_uid: uid, entry_reference: ref).source

  defp merchant(uid, ref),
    do: Repo.get_by(Transaction, account_uid: uid, entry_reference: ref).merchant_canonical

  defp seed do
    Repo.insert!(%Session{
      session_id: "s1",
      aspsp_name: "B",
      aspsp_country: "DE",
      psu_type: "personal",
      created_at: "t",
      status: "active"
    })

    Repo.insert!(%Account{uid: "a1", session_id: "s1", name: "Checking", currency: "EUR"})
    tx("e_grocer", -3000, creditor_name: "GROCER SAYS THANKS")
    tx("e_acme", -1500, creditor_name: "ACME Mktp XX*2A")
  end

  defp tx(ref, cents, opts) do
    Repo.insert!(%Transaction{
      account_uid: "a1",
      entry_reference: ref,
      booking_date: "2026-06-01",
      amount_cents: cents,
      currency: "EUR",
      status: "BOOK",
      creditor_name: opts[:creditor_name],
      raw_json: "{}",
      fetched_at: "t"
    })
  end
end
