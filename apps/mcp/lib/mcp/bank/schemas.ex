defmodule Mcp.Bank.Session do
  @moduledoc "An Enable Banking consent session (one per auth flow). PK = the EB session_id."
  use Ecto.Schema
  @primary_key {:session_id, :string, autogenerate: false}
  schema "sessions" do
    field :aspsp_name, :string
    field :aspsp_country, :string
    field :psu_type, :string
    field :created_at, :string
    field :valid_until, :string
    field :status, :string, default: "active"
  end
end

defmodule Mcp.Bank.Account do
  @moduledoc "A linked bank account. PK = the EB account uid; `label` is a user rename."
  use Ecto.Schema
  @primary_key {:uid, :string, autogenerate: false}
  schema "accounts" do
    field :session_id, :string
    field :iban, :string
    field :name, :string
    field :currency, :string
    field :cash_account_type, :string
    field :product, :string
    field :label, :string
  end
end

defmodule Mcp.Bank.Transaction do
  @moduledoc "A synced transaction. Composite PK (account_uid, entry_reference); amounts in signed minor units; `merchant_canonical` is the normalized counterparty."
  use Ecto.Schema
  @primary_key false
  schema "transactions" do
    field :account_uid, :string, primary_key: true
    field :entry_reference, :string, primary_key: true
    field :booking_date, :string
    field :value_date, :string
    field :amount_cents, :integer
    field :currency, :string
    field :status, :string
    field :creditor_name, :string
    field :debtor_name, :string
    field :remittance_info, :string
    field :raw_json, :string
    field :fetched_at, :string
    field :merchant_canonical, :string
  end
end

defmodule Mcp.Bank.BalanceHistory do
  @moduledoc "A point-in-time balance snapshot. Composite PK (account_uid, snapshot_at, balance_type)."
  use Ecto.Schema
  @primary_key false
  schema "balances_history" do
    field :account_uid, :string, primary_key: true
    field :snapshot_at, :string, primary_key: true
    field :balance_type, :string, primary_key: true
    field :amount_cents, :integer
    field :currency, :string
  end
end

defmodule Mcp.Bank.Category do
  @moduledoc "A user-curated spending category. `kind` is a label (expense|income|transfer), not a sign."
  use Ecto.Schema

  schema "categories" do
    field :name, :string
    field :kind, :string
    field :created_at, :string
  end
end

defmodule Mcp.Bank.CategoryRule do
  @moduledoc "A deterministic categorization rule (contains/exact/regex), evaluated in priority order."
  use Ecto.Schema

  schema "category_rules" do
    field :category_id, :integer
    field :priority, :integer, default: 100
    field :match_field, :string
    field :match_type, :string
    field :pattern, :string
    field :direction, :string
    field :min_cents, :integer
    field :max_cents, :integer
    field :account_uid, :string
    field :enabled, :integer, default: 1
    field :created_at, :string
  end
end

defmodule Mcp.Bank.TransactionCategory do
  @moduledoc "A transaction's category assignment. `source` 'manual' pins it through re-sync/re-rules."
  use Ecto.Schema
  @primary_key false
  schema "transaction_category" do
    field :account_uid, :string, primary_key: true
    field :entry_reference, :string, primary_key: true
    field :category_id, :integer
    field :source, :string
    field :rule_id, :integer
    field :assigned_at, :string
  end
end

defmodule Mcp.Bank.MerchantAlias do
  @moduledoc "A user- or agent-authored alias collapsing raw counterparty spellings to a canonical name."
  use Ecto.Schema

  schema "merchant_aliases" do
    field :match_type, :string
    field :pattern, :string
    field :canonical, :string
    field :priority, :integer, default: 100
    field :enabled, :integer, default: 1
    field :created_at, :string
  end
end

defmodule Mcp.Bank.Nudge do
  @moduledoc "A transient alert (session expiring / reauth needed). Open while acknowledged_at is NULL."
  use Ecto.Schema

  schema "nudges" do
    field :created_at, :string
    field :kind, :string
    field :payload_json, :string
    field :acknowledged_at, :string
  end
end

defmodule Mcp.Bank.Job do
  @moduledoc "A scheduled background job record (sync/snapshot/expiry/categorize/normalize)."
  use Ecto.Schema

  schema "jobs" do
    field :kind, :string
    field :cron, :string
    field :next_run_at, :string
    field :params_json, :string, default: "{}"
    field :enabled, :integer, default: 1
    field :created_at, :string
  end
end

defmodule Mcp.Bank.JobRun do
  @moduledoc "An execution record for a job (audit log)."
  use Ecto.Schema

  schema "job_runs" do
    field :job_id, :integer
    field :started_at, :string
    field :ended_at, :string
    field :status, :string
    field :result_json, :string
  end
end
