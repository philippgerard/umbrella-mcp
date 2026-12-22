# Bank tools (§10.2) — PSD2/Enable Banking, the highest-sensitivity context. This
# file is the LOCAL surface: reads over the synced cache + local curation. NO
# Enable Banking calls here — `auth_start`/`auth_complete`/`delete_session` (through
# the §13.5 gate), the SCA callback, and the sync jobs land in a later slice. With
# an empty bank.db the reads return empty (fail-closed, safe to deploy).

defmodule Mcp.Bank.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)
  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}
end

defmodule Mcp.Tools.BankHealth do
  @moduledoc "Bank context health: cache counts (sessions/accounts/transactions) and whether Enable Banking is configured."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.health"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Bank.health()), frame}
end

defmodule Mcp.Tools.BankListSessions do
  @moduledoc "List the stored Enable Banking consent sessions (active/expired/revoked) with their banks and validity."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_sessions"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Bank.list_sessions()), frame}
end

defmodule Mcp.Tools.BankListAccounts do
  @moduledoc "List the linked bank accounts (uid, name, label, IBAN, currency, type)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_accounts"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Bank.list_accounts()), frame}
end

defmodule Mcp.Tools.BankSetAccountLabel do
  @moduledoc "Set a user-facing label (rename) on an account. Local curation only (bank:write); does not touch the bank."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.set_account_label"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :account_uid, :string, required: true, description: "Account uid (from list_accounts)."
    field :label, :string, required: true, description: "New label (empty to clear)."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)
    reply(Mcp.Bank.set_account_label(p["account_uid"], p["label"]), frame)
  end
end

defmodule Mcp.Tools.BankListTransactions do
  @moduledoc "List cached transactions for one account, newest first; normalized fields only (no raw provider JSON). Each row's entry_reference is the id used by set_transaction_category. Optional from/to (YYYY-MM-DD booking-date bounds), limit (default 50, max 500), offset. Amounts are signed minor units (positive = inflow)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_transactions"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string, required: true, description: "Account uid (from list_accounts)."
    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."
    field :limit, :integer, required: false, description: "Max rows (default 50, max 500)."
    field :offset, :integer, required: false, description: "Pagination offset."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Bank.list_transactions(s(params)), frame)
end

defmodule Mcp.Tools.BankLatestBalances do
  @moduledoc "Latest balance snapshot per balance type (e.g. closingBooked, expected) for an account."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.latest_balances"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string, required: true, description: "Account uid (from list_accounts)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Bank.latest_balances(s(params)["account_uid"]), frame)
end

defmodule Mcp.Tools.BankListCategories do
  @moduledoc "List spending categories (id, name, kind)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_categories"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Bank.list_categories()), frame}
end

defmodule Mcp.Tools.BankCreateCategory do
  @moduledoc "Create a spending category. kind is expense, income, or transfer; the name is case-insensitively unique. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.create_category"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :name, :string, required: true, description: "Category name (e.g. Groceries)."
    field :kind, :string, required: true, description: "expense | income | transfer."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)
    reply(Mcp.Bank.create_category(p["name"], p["kind"]), frame)
  end
end

defmodule Mcp.Tools.BankDeleteCategory do
  @moduledoc "Delete a category by id; its rules and assignments are removed too. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.delete_category"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :id, :integer, required: true, description: "Category id (from list_categories)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Bank.delete_category(s(params)["id"]), frame)
end

defmodule Mcp.Tools.BankListNudges do
  @moduledoc "List open nudges (e.g. a session expiring or needing re-consent)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_nudges"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Bank.list_nudges()), frame}
end

defmodule Mcp.Tools.BankAckNudge do
  @moduledoc "Acknowledge (dismiss) a nudge by id. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.ack_nudge"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :id, :integer, required: true, description: "Nudge id (from list_nudges)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Bank.ack_nudge(s(params)["id"]), frame)
end

# ── reports (bank:read; multi-currency — never sums across currencies) ────────
# Every report accepts the same optional scope: account_uid / from / to / currency.

defmodule Mcp.Tools.BankReportSummary do
  @moduledoc "Totals (inflow/outflow/net/count) per currency over the scope. Currencies are never summed together."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.report_summary"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Limit to one account (from list_accounts)."

    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."

    field :currency, :string,
      required: false,
      description: "Limit to one ISO 4217 currency (e.g. EUR)."
  end

  @impl true
  def execute(params, frame), do: {:reply, json(Mcp.Bank.Reports.summary(s(params))), frame}
end

defmodule Mcp.Tools.BankReportByMonth do
  @moduledoc "Cashflow grouped by (month, currency): inflow/outflow/net per month per currency."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.report_by_month"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Limit to one account (from list_accounts)."

    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."

    field :currency, :string,
      required: false,
      description: "Limit to one ISO 4217 currency (e.g. EUR)."
  end

  @impl true
  def execute(params, frame), do: {:reply, json(Mcp.Bank.Reports.by_month(s(params))), frame}
end

defmodule Mcp.Tools.BankReportByCounterparty do
  @moduledoc "Top counterparties by flow per currency. direction = out (default) or in; limit default 20."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.report_by_counterparty"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Limit to one account (from list_accounts)."

    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."

    field :currency, :string,
      required: false,
      description: "Limit to one ISO 4217 currency (e.g. EUR)."

    field :direction, :string, required: false, description: "out (default) or in."

    field :limit, :integer,
      required: false,
      description: "Max counterparties (default 20, max 100)."
  end

  @impl true
  def execute(params, frame),
    do: {:reply, json(Mcp.Bank.Reports.by_counterparty(s(params))), frame}
end

defmodule Mcp.Tools.BankReportByCategory do
  @moduledoc "Net/inflow/outflow grouped by category per currency; uncategorized transactions fall into an (uncategorized) bucket."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.report_by_category"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Limit to one account (from list_accounts)."

    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."

    field :currency, :string,
      required: false,
      description: "Limit to one ISO 4217 currency (e.g. EUR)."
  end

  @impl true
  def execute(params, frame), do: {:reply, json(Mcp.Bank.Reports.by_category(s(params))), frame}
end

defmodule Mcp.Tools.BankReportRecurring do
  @moduledoc "Detect recurring streams (cadence, average amount, estimated monthly burn, next expected date) per counterparty+currency. direction = out (default) or in."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.report_recurring"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Limit to one account (from list_accounts)."

    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."

    field :currency, :string,
      required: false,
      description: "Limit to one ISO 4217 currency (e.g. EUR)."

    field :direction, :string, required: false, description: "out (default) or in."
  end

  @impl true
  def execute(params, frame), do: {:reply, json(Mcp.Bank.Reports.recurring(s(params))), frame}
end

defmodule Mcp.Tools.BankSuggestRules do
  @moduledoc "Top counterparties among UNcategorized transactions per currency — a source for new category rules. direction = out (default) or in; limit default 20."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.suggest_rules"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Limit to one account (from list_accounts)."

    field :from, :string, required: false, description: "Booking-date lower bound (YYYY-MM-DD)."
    field :to, :string, required: false, description: "Booking-date upper bound (YYYY-MM-DD)."

    field :currency, :string,
      required: false,
      description: "Limit to one ISO 4217 currency (e.g. EUR)."

    field :direction, :string, required: false, description: "out (default) or in."
    field :limit, :integer, required: false, description: "Max suggestions (default 20, max 100)."
  end

  @impl true
  def execute(params, frame), do: {:reply, json(Mcp.Bank.Reports.suggest_rules(s(params))), frame}
end

# ── categorization + merchant curation (regex DISABLED — re2 gate, §10.2) ─────

defmodule Mcp.Tools.BankListCategoryRules do
  @moduledoc "List category rules in evaluation order (priority asc, then id)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_category_rules"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Bank.Curation.list_category_rules()), frame}
end

defmodule Mcp.Tools.BankAddCategoryRule do
  @moduledoc "Add a deterministic categorization rule and immediately re-categorize matching transactions. match_type is contains or exact (regex is not enabled in this build). Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.add_category_rule"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :category_id, :integer,
      required: true,
      description: "Category to assign (from list_categories)."

    field :match_field, :string, required: true, description: "counterparty | remittance | any."

    field :match_type, :string,
      required: true,
      description: "contains | exact (regex not enabled)."

    field :pattern, :string,
      required: true,
      description: "The substring/value to match (max 200 chars)."

    field :priority, :integer, required: false, description: "Lower runs first (default 100)."
    field :direction, :string, required: false, description: "in | out (default any)."

    field :min_cents, :integer,
      required: false,
      description: "Absolute amount floor (minor units)."

    field :max_cents, :integer,
      required: false,
      description: "Absolute amount ceiling (minor units)."

    field :account_uid, :string,
      required: false,
      description: "Scope to one account (default any)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Bank.Curation.add_category_rule(s(params)), frame)
end

defmodule Mcp.Tools.BankDeleteCategoryRule do
  @moduledoc "Delete a category rule by id; its assignments are removed and remaining rules re-applied. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.delete_category_rule"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :id, :integer, required: true, description: "Rule id (from list_category_rules)."
  end

  @impl true
  def execute(params, frame),
    do: reply(Mcp.Bank.Curation.delete_category_rule(s(params)["id"]), frame)
end

defmodule Mcp.Tools.BankSetTransactionCategory do
  @moduledoc "Manually set (or clear, by omitting category_id) a transaction's category. A manual assignment is pinned and survives re-sync and re-categorization. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.set_transaction_category"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :account_uid, :string, required: true, description: "Account uid (from list_accounts)."

    field :entry_reference, :string,
      required: true,
      description: "Transaction entry_reference (from list_transactions)."

    field :category_id, :integer,
      required: false,
      description: "Category id; omit to clear the assignment."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    reply(
      Mcp.Bank.Curation.set_transaction_category(
        p["account_uid"],
        p["entry_reference"],
        p["category_id"]
      ),
      frame
    )
  end
end

defmodule Mcp.Tools.BankRecategorize do
  @moduledoc "Re-apply all enabled rules to non-manual transactions now (optionally scoped to one account). Manual assignments are untouched. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.recategorize"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Scope to one account (default all)."
  end

  @impl true
  def execute(params, frame), do: {:reply, json(Mcp.Bank.Curation.recategorize(s(params))), frame}
end

defmodule Mcp.Tools.BankListMerchantAliases do
  @moduledoc "List merchant aliases in evaluation order (priority asc, then id)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.list_merchant_aliases"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
  end

  @impl true
  def execute(_params, frame),
    do: {:reply, json(Mcp.Bank.Curation.list_merchant_aliases()), frame}
end

defmodule Mcp.Tools.BankAddMerchantAlias do
  @moduledoc "Add a merchant alias (raw counterparty pattern -> canonical name) and re-normalize. match_type is contains (>=4 chars) or exact; regex is not enabled in this build. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.add_merchant_alias"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :match_type, :string,
      required: true,
      description: "contains | exact (regex not enabled)."

    field :pattern, :string,
      required: true,
      description: "Matched against the RAW counterparty (contains needs >=4 chars; max 200)."

    field :canonical, :string,
      required: true,
      description: "Display name the raw spellings collapse to."

    field :priority, :integer, required: false, description: "Lower runs first (default 100)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Bank.Curation.add_merchant_alias(s(params)), frame)
end

defmodule Mcp.Tools.BankDeleteMerchantAlias do
  @moduledoc "Delete a merchant alias by id and re-normalize. Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.delete_merchant_alias"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :id, :integer, required: true, description: "Alias id (from list_merchant_aliases)."
  end

  @impl true
  def execute(params, frame),
    do: reply(Mcp.Bank.Curation.delete_merchant_alias(s(params)["id"]), frame)
end

defmodule Mcp.Tools.BankNormalizeMerchants do
  @moduledoc "Recompute merchant_canonical on transactions by re-applying aliases (optionally one account). Local curation (bank:write)."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:write"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.normalize_merchants"
  @impl Mcp.Tool
  def scopes, do: ["bank:write"]

  schema do
    field :account_uid, :string,
      required: false,
      description: "Scope to one account (default all)."
  end

  @impl true
  def execute(params, frame),
    do: {:reply, json(Mcp.Bank.Curation.normalize_merchants(s(params))), frame}
end

defmodule Mcp.Tools.BankSuggestMerchantAliases do
  @moduledoc "Top raw counterparty spellings by transaction count, with their current canonical — a source for new aliases."
  use Anubis.Server.Component, type: :tool, scopes: ["bank:read"]
  use Mcp.Tool
  import Mcp.Bank.ToolUtil
  @impl Mcp.Tool
  def name, do: "bank.suggest_merchant_aliases"
  @impl Mcp.Tool
  def scopes, do: ["bank:read"]

  schema do
    field :limit, :integer, required: false, description: "Max suggestions (default 30, max 100)."
  end

  @impl true
  def execute(params, frame),
    do: {:reply, json(Mcp.Bank.Curation.suggest_merchant_aliases(s(params))), frame}
end
