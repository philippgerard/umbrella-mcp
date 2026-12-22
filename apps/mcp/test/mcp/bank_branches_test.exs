defmodule Mcp.BankBranchesTest do
  @moduledoc "Branch coverage for Bank reads/curation/tool-wrappers (error + edge paths)."
  use ExUnit.Case, async: false
  import Ecto.Query
  import Mcp.ToolHelpers

  alias Mcp.Bank
  alias Mcp.Bank.Curation
  alias Mcp.Repos.Bank, as: Repo

  alias Mcp.Bank.{
    Account,
    Category,
    CategoryRule,
    Nudge,
    Session,
    Transaction,
    TransactionCategory
  }

  alias Mcp.Tools.{
    BankAckNudge,
    BankAddCategoryRule,
    BankAddMerchantAlias,
    BankCreateCategory,
    BankDeleteCategory,
    BankDeleteCategoryRule,
    BankDeleteMerchantAlias,
    BankHealth,
    BankLatestBalances,
    BankListAccounts,
    BankListCategories,
    BankListCategoryRules,
    BankListMerchantAliases,
    BankListNudges,
    BankListSessions,
    BankListTransactions,
    BankNormalizeMerchants,
    BankRecategorize,
    BankReportByCategory,
    BankReportByCounterparty,
    BankReportByMonth,
    BankReportRecurring,
    BankReportSummary,
    BankSetAccountLabel,
    BankSetTransactionCategory,
    BankSuggestMerchantAliases,
    BankSuggestRules
  }

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  describe "bank domain branches" do
    test "create_category rejects a blank (whitespace) name" do
      assert {:error, m} = Bank.create_category("   ", "expense")
      assert m =~ "name is required"
    end

    test "delete_category rejects a non-integer id and an unknown id" do
      assert {:error, m} = Bank.delete_category("not-int")
      assert m =~ "id must be an integer"
      assert {:error, m2} = Bank.delete_category(9999)
      assert m2 =~ "No category with id"
    end

    test "set_account_label clears with a blank label" do
      session!()
      account!("acc-1")
      assert {:ok, %{"label" => nil}} = Bank.set_account_label("acc-1", "")
    end

    test "list_transactions clamps the limit, floors the offset, and paginates past the end" do
      session!()
      account!("acc-1")
      for i <- 1..3, do: tx!("acc-1", "e#{i}", booking_date: "2026-06-0#{i}")

      assert {:ok, %{"transactions" => all}} =
               Bank.list_transactions(%{
                 "account_uid" => "acc-1",
                 "limit" => 1000,
                 "offset" => -5
               })

      assert length(all) == 3

      # a non-integer limit falls back to the default
      assert {:ok, %{"transactions" => [_ | _]}} =
               Bank.list_transactions(%{"account_uid" => "acc-1", "limit" => "abc"})

      assert {:ok, %{"transactions" => []}} =
               Bank.list_transactions(%{"account_uid" => "acc-1", "offset" => 10})
    end

    test "latest_balances requires an account_uid" do
      assert {:error, _} = Bank.latest_balances("")
      assert {:error, _} = Bank.latest_balances(nil)
    end

    test "ack_nudge rejects a non-integer id and an unknown id" do
      assert {:error, m} = Bank.ack_nudge("x")
      assert m =~ "id must be an integer"
      assert {:error, m2} = Bank.ack_nudge(9999)
      assert m2 =~ "No nudge"
    end

    test "list_sessions returns the session view" do
      session!()

      assert %{"sessions" => [%{"session_id" => "s1", "aspsp_name" => "B"}]} =
               Bank.list_sessions()
    end

    test "list_nudges decodes payloads and falls back on un-decodable JSON" do
      Repo.insert!(%Nudge{kind: "ok", payload_json: ~s({"n":1}), created_at: "t3"})
      Repo.insert!(%Nudge{kind: "bad", payload_json: "{not json", created_at: "t2"})

      %{"nudges" => ns} = Bank.list_nudges()
      by = Map.new(ns, &{&1["kind"], &1["payload"]})
      assert by["ok"] == %{"n" => 1}
      assert by["bad"] == "{not json"
    end

    test "health reflects eb_configured when the keys are present" do
      Application.put_env(:mcp, :eb_app_id, "app")
      Application.put_env(:mcp, :eb_private_key_pem, "PEM")

      on_exit(fn ->
        Application.delete_env(:mcp, :eb_app_id)
        Application.delete_env(:mcp, :eb_private_key_pem)
      end)

      assert Bank.eb_configured?()
      h = Bank.health()
      assert h["eb_configured"] == true
      assert h["note"] =~ "Live banking configured"
    end
  end

  describe "bank tool wrappers" do
    test "every bank tool replies through execute/2" do
      session!()
      account!("acc-1")
      tx!("acc-1", "e1", creditor_name: "GROCER", amount_cents: -3000, booking_date: "2026-06-01")
      tx!("acc-1", "e2", debtor_name: "Employer", amount_cents: 2000, booking_date: "2026-06-10")
      Repo.insert!(%Nudge{kind: "x", payload_json: ~s({"a":1}), created_at: "t"})

      # reads
      assert {:ok, _} = call_tool(BankHealth, %{})
      assert {:ok, %{"sessions" => [_]}} = call_tool(BankListSessions, %{})
      assert {:ok, %{"accounts" => [_]}} = call_tool(BankListAccounts, %{})

      assert {:ok, %{"transactions" => _}} =
               call_tool(BankListTransactions, %{account_uid: "acc-1"})

      assert {:ok, %{"balances" => _}} = call_tool(BankLatestBalances, %{account_uid: "acc-1"})
      assert {:ok, %{"categories" => _}} = call_tool(BankListCategories, %{})
      assert {:ok, %{"nudges" => [%{"id" => nid}]}} = call_tool(BankListNudges, %{})
      assert {:ok, %{"rules" => _}} = call_tool(BankListCategoryRules, %{})
      assert {:ok, %{"aliases" => _}} = call_tool(BankListMerchantAliases, %{})
      assert {:ok, %{"suggestions" => _}} = call_tool(BankSuggestMerchantAliases, %{})

      # reports
      assert {:ok, %{"by_currency" => _}} = call_tool(BankReportSummary, %{})
      assert {:ok, %{"by_month" => _}} = call_tool(BankReportByMonth, %{})
      assert {:ok, %{"counterparties" => _}} = call_tool(BankReportByCounterparty, %{})
      assert {:ok, %{"by_category" => _}} = call_tool(BankReportByCategory, %{})
      assert {:ok, %{"recurring" => _}} = call_tool(BankReportRecurring, %{})
      assert {:ok, %{"suggestions" => _}} = call_tool(BankSuggestRules, %{})

      # writes
      assert {:ok, %{"id" => cid}} =
               call_tool(BankCreateCategory, %{name: "Food", kind: "expense"})

      assert {:ok, %{"rule" => %{"id" => rid}}} =
               call_tool(BankAddCategoryRule, %{
                 category_id: cid,
                 match_field: "any",
                 match_type: "contains",
                 pattern: "GROCER"
               })

      assert {:ok, %{"account_uid" => "acc-1"}} =
               call_tool(BankSetTransactionCategory, %{
                 account_uid: "acc-1",
                 entry_reference: "e1",
                 category_id: cid
               })

      assert {:ok, %{"applied" => _}} = call_tool(BankRecategorize, %{})

      assert {:ok, %{"alias" => %{"id" => aid}}} =
               call_tool(BankAddMerchantAlias, %{
                 match_type: "contains",
                 pattern: "GROCER",
                 canonical: "Grocer"
               })

      assert {:ok, %{"updated" => _}} = call_tool(BankNormalizeMerchants, %{})
      assert {:ok, %{"deleted" => ^aid}} = call_tool(BankDeleteMerchantAlias, %{id: aid})
      assert {:ok, %{"deleted" => ^rid}} = call_tool(BankDeleteCategoryRule, %{id: rid})

      assert {:ok, %{"label" => "Main"}} =
               call_tool(BankSetAccountLabel, %{account_uid: "acc-1", label: "Main"})

      assert {:ok, %{"acknowledged" => ^nid}} = call_tool(BankAckNudge, %{id: nid})
      assert {:ok, %{"deleted" => ^cid}} = call_tool(BankDeleteCategory, %{id: cid})

      # an {:error, _} domain result flows through reply/2 -> err/1
      assert {:error, msg} = call_tool(BankSetAccountLabel, %{account_uid: "ghost", label: "x"})
      assert msg =~ "No account"
    end
  end

  describe "curation branches" do
    test "add_category_rule surfaces every validation error" do
      c = cat!("X")

      assert {:error, m1} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "bogus",
                 "match_type" => "contains",
                 "pattern" => "a"
               })

      assert m1 =~ "match_field"

      assert {:error, m2} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => ""
               })

      assert m2 =~ "pattern is required"

      assert {:error, m3} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => String.duplicate("a", 201)
               })

      assert m3 =~ "too long"

      assert {:error, m4} =
               Curation.add_category_rule(%{
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => "a"
               })

      assert m4 =~ "category_id is required"

      assert {:error, m5} =
               Curation.add_category_rule(%{
                 "category_id" => 9999,
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => "a"
               })

      assert m5 =~ "No category with id"

      assert {:error, m6} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => "a",
                 "direction" => "sideways"
               })

      assert m6 =~ "direction must be"
    end

    test "exact match_type matches only an exact counterparty" do
      session!()
      account!("a1")
      tx!("a1", "exact", creditor_name: "GROCER", amount_cents: -3000)
      tx!("a1", "near", creditor_name: "GROCER City", amount_cents: -100)
      c = cat!("G")

      assert {:ok, _} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "counterparty",
                 "match_type" => "exact",
                 "pattern" => "grocer"
               })

      assert assigned("a1", "exact") == c.id
      assert assigned("a1", "near") == nil
      assert %{"rules" => [_ | _]} = Curation.list_category_rules()
    end

    test "direction, amount floor, and account scoping narrow the matcher" do
      session!()
      account!("a1")
      account!("a2")
      tx!("a1", "out_big", creditor_name: "GROCER", amount_cents: -3000)
      tx!("a1", "in_pos", debtor_name: "GROCER", amount_cents: 5000)
      tx!("a2", "other_acct", creditor_name: "GROCER", amount_cents: -3000)
      c = cat!("G")

      assert {:ok, _} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "counterparty",
                 "match_type" => "contains",
                 "pattern" => "GROCER",
                 "direction" => "out",
                 "min_cents" => 2000,
                 "account_uid" => "a1"
               })

      assert assigned("a1", "out_big") == c.id
      # direction "out" excludes the inflow; account scope excludes a2
      assert assigned("a1", "in_pos") == nil
      assert assigned("a2", "other_acct") == nil
    end

    test "match_field remittance matches the remittance text only" do
      session!()
      account!("a1")
      tx!("a1", "r1", creditor_name: "Unknown", remittance_info: "STREAMCO subscription")
      tx!("a1", "r2", creditor_name: "STREAMCO", remittance_info: "x")
      c = cat!("Sub")

      assert {:ok, _} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "remittance",
                 "match_type" => "contains",
                 "pattern" => "streamco"
               })

      assert assigned("a1", "r1") == c.id
      assert assigned("a1", "r2") == nil
    end

    test "any field + max_cents ceiling, and a disabled regex row never matches" do
      session!()
      account!("a1")
      tx!("a1", "cheap", creditor_name: "CAFE", amount_cents: -500)
      tx!("a1", "pricey", creditor_name: "CAFE", amount_cents: -9000)
      c = cat!("Coffee")

      assert {:ok, _} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => "cafe",
                 "max_cents" => 1000
               })

      assert assigned("a1", "cheap") == c.id
      assert assigned("a1", "pricey") == nil

      # a pre-existing regex row (the DISABLED path) would win at priority 1 if
      # honored; the matcher must treat it as a non-match instead.
      other = cat!("Regex")

      Repo.insert!(%CategoryRule{
        category_id: other.id,
        priority: 1,
        match_field: "any",
        match_type: "regex",
        pattern: ".*",
        enabled: 1,
        created_at: "t"
      })

      Curation.recategorize(%{})
      assert assigned("a1", "cheap") == c.id
    end

    test "recategorize clears stale rule assignments when a rule stops matching" do
      session!()
      account!("a1")
      tx!("a1", "t1", creditor_name: "GROCER", amount_cents: -3000)
      c = cat!("G")

      assert {:ok, _} =
               Curation.add_category_rule(%{
                 "category_id" => c.id,
                 "match_field" => "any",
                 "match_type" => "contains",
                 "pattern" => "GROCER"
               })

      assert assigned("a1", "t1") == c.id

      from(r in CategoryRule) |> Repo.update_all(set: [enabled: 0])

      assert %{"cleared" => cleared} = Curation.recategorize(%{})
      assert cleared >= 1
      assert assigned("a1", "t1") == nil
    end

    test "set_transaction_category: non-existent, clear, and unknown category" do
      session!()
      account!("a1")
      tx!("a1", "t1", creditor_name: "GROCER", amount_cents: -3000)
      c = cat!("G")

      assert {:error, m} = Curation.set_transaction_category("a1", "nope", c.id)
      assert m =~ "No such transaction"

      assert {:ok, %{"source" => "manual"}} = Curation.set_transaction_category("a1", "t1", c.id)
      assert {:ok, %{"cleared" => true}} = Curation.set_transaction_category("a1", "t1", nil)
      assert assigned("a1", "t1") == nil

      assert {:error, m2} = Curation.set_transaction_category("a1", "t1", 9999)
      assert m2 =~ "No category with id"
    end

    test "delete_category_rule rejects a non-integer id and an unknown id" do
      assert {:error, m} = Curation.delete_category_rule("abc")
      assert m =~ "id must be an integer"
      assert {:error, m2} = Curation.delete_category_rule(9999)
      assert m2 =~ "No rule with id"
    end

    test "add_merchant_alias validation + an exact alias collapses the raw spelling" do
      session!()
      account!("a1")
      tx!("a1", "acme", creditor_name: "ACME MKTP XX")

      assert {:error, m1} =
               Curation.add_merchant_alias(%{
                 "match_type" => "contains",
                 "pattern" => "ACME",
                 "canonical" => ""
               })

      assert m1 =~ "canonical is required"

      assert {:error, m2} =
               Curation.add_merchant_alias(%{
                 "match_type" => "contains",
                 "pattern" => "",
                 "canonical" => "Acme"
               })

      assert m2 =~ "pattern is required"

      # a missing canonical key (non-binary) is rejected too
      assert {:error, m3} =
               Curation.add_merchant_alias(%{"match_type" => "contains", "pattern" => "ACME"})

      assert m3 =~ "canonical is required"

      assert {:ok, %{"alias" => %{"id" => _}}} =
               Curation.add_merchant_alias(%{
                 "match_type" => "exact",
                 "pattern" => "ACME MKTP XX",
                 "canonical" => "Acme"
               })

      assert merchant("a1", "acme") == "Acme"
    end

    test "delete_merchant_alias errors, list + suggest report counts and canonical" do
      session!()
      account!("a1")
      tx!("a1", "x1", creditor_name: "COFFEECO")
      tx!("a1", "x2", creditor_name: "COFFEECO")

      assert {:error, m} = Curation.delete_merchant_alias("abc")
      assert m =~ "id must be an integer"
      assert {:error, m2} = Curation.delete_merchant_alias(9999)
      assert m2 =~ "No alias with id"

      assert {:ok, %{"alias" => %{"id" => aid}}} =
               Curation.add_merchant_alias(%{
                 "match_type" => "contains",
                 "pattern" => "COFFE",
                 "canonical" => "Coffeeco"
               })

      assert %{"aliases" => [_ | _]} = Curation.list_merchant_aliases()

      assert %{"suggestions" => sugg} = Curation.suggest_merchant_aliases(%{"limit" => 5})
      star = Enum.find(sugg, &(&1["raw"] == "COFFEECO"))
      assert star["count"] == 2
      assert star["current_canonical"] == "Coffeeco"

      assert {:ok, %{"deleted" => ^aid}} = Curation.delete_merchant_alias(aid)
    end

    test "normalize_merchants scopes by account, base-normalizes, and tolerates a nil counterparty" do
      session!()
      account!("a1")
      account!("a2")
      tx!("a1", "n1", creditor_name: "  Mixed   CASE  ")
      tx!("a2", "n2", creditor_name: "OTHER")
      tx!("a1", "n3")

      assert %{"updated" => u} = Curation.normalize_merchants(%{"account_uid" => "a1"})
      assert u >= 1
      assert merchant("a1", "n1") == "mixed case"
      assert merchant("a1", "n3") == nil
      # a2 is out of scope and stays untouched
      assert merchant("a2", "n2") == nil
    end
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp session! do
    Repo.insert!(%Session{
      session_id: "s1",
      aspsp_name: "B",
      aspsp_country: "DE",
      psu_type: "personal",
      created_at: "t",
      status: "active"
    })
  end

  defp account!(uid) do
    Repo.insert!(%Account{
      uid: uid,
      session_id: "s1",
      name: "Checking",
      currency: "EUR",
      iban: "DE00"
    })
  end

  defp tx!(uid, ref, opts \\ []) do
    Repo.insert!(%Transaction{
      account_uid: uid,
      entry_reference: ref,
      booking_date: Keyword.get(opts, :booking_date, "2026-06-01"),
      amount_cents: Keyword.get(opts, :amount_cents, -100),
      currency: Keyword.get(opts, :currency, "EUR"),
      status: "BOOK",
      creditor_name: Keyword.get(opts, :creditor_name),
      debtor_name: Keyword.get(opts, :debtor_name),
      remittance_info: Keyword.get(opts, :remittance_info),
      raw_json: "{}",
      fetched_at: "t"
    })
  end

  defp cat!(name), do: Repo.insert!(%Category{name: name, kind: "expense", created_at: "t"})

  defp assigned(uid, ref) do
    case Repo.get_by(TransactionCategory, account_uid: uid, entry_reference: ref) do
      nil -> nil
      tc -> tc.category_id
    end
  end

  defp merchant(uid, ref),
    do: Repo.get_by(Transaction, account_uid: uid, entry_reference: ref).merchant_canonical
end
