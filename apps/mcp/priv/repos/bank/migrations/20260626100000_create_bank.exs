defmodule Mcp.Repos.Bank.Migrations.CreateBank do
  use Ecto.Migration

  # Adopt-in-place (§10.7): the FINAL cumulative schema of the predecessor bank DB
  # (migrations 001_init + 002_categorization + 003_merchant), all IF NOT EXISTS so
  # the live bank.db is used as-is when adopted. `merchant_canonical` (added by an
  # ALTER in 003) is inlined into the transactions CREATE here, since ALTER ADD
  # COLUMN is not idempotent; on the adopted DB the table is skipped anyway.
  # Cascades are enforced in application code (not relied on via PRAGMA), so the FK
  # clauses are declarative/for-fidelity.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS banks (
      aspsp_name TEXT NOT NULL,
      aspsp_country TEXT NOT NULL,
      PRIMARY KEY (aspsp_name, aspsp_country)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS sessions (
      session_id TEXT PRIMARY KEY,
      aspsp_name TEXT NOT NULL,
      aspsp_country TEXT NOT NULL,
      psu_type TEXT NOT NULL CHECK (psu_type IN ('personal','business')),
      created_at TEXT NOT NULL,
      valid_until TEXT,
      status TEXT NOT NULL DEFAULT 'active'
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS accounts (
      uid TEXT PRIMARY KEY,
      session_id TEXT NOT NULL REFERENCES sessions(session_id) ON DELETE CASCADE,
      iban TEXT,
      name TEXT,
      currency TEXT,
      cash_account_type TEXT,
      product TEXT,
      label TEXT
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_accounts_session ON accounts (session_id)")

    execute("""
    CREATE TABLE IF NOT EXISTS transactions (
      account_uid TEXT NOT NULL REFERENCES accounts(uid) ON DELETE CASCADE,
      entry_reference TEXT NOT NULL,
      booking_date TEXT,
      value_date TEXT,
      amount_cents INTEGER NOT NULL,
      currency TEXT NOT NULL,
      status TEXT NOT NULL,
      creditor_name TEXT,
      debtor_name TEXT,
      remittance_info TEXT,
      raw_json TEXT NOT NULL,
      fetched_at TEXT NOT NULL,
      merchant_canonical TEXT,
      PRIMARY KEY (account_uid, entry_reference)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_txn_booking ON transactions (account_uid, booking_date DESC)")
    execute("CREATE INDEX IF NOT EXISTS idx_txn_merchant ON transactions (merchant_canonical)")

    execute("""
    CREATE TABLE IF NOT EXISTS balances_history (
      account_uid TEXT NOT NULL REFERENCES accounts(uid) ON DELETE CASCADE,
      snapshot_at TEXT NOT NULL,
      balance_type TEXT NOT NULL,
      amount_cents INTEGER NOT NULL,
      currency TEXT NOT NULL,
      PRIMARY KEY (account_uid, snapshot_at, balance_type)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS jobs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL,
      cron TEXT,
      next_run_at TEXT,
      params_json TEXT NOT NULL DEFAULT '{}',
      enabled INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS job_runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      job_id INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
      started_at TEXT NOT NULL,
      ended_at TEXT,
      status TEXT NOT NULL,
      result_json TEXT
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_runs_job ON job_runs (job_id, started_at DESC)")

    execute("""
    CREATE TABLE IF NOT EXISTS nudges (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      created_at TEXT NOT NULL,
      kind TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      acknowledged_at TEXT
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_nudges_open ON nudges (acknowledged_at) WHERE acknowledged_at IS NULL")

    execute("""
    CREATE TABLE IF NOT EXISTS categories (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT NOT NULL,
      kind TEXT NOT NULL CHECK (kind IN ('expense','income','transfer')),
      created_at TEXT NOT NULL
    )
    """)

    execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_categories_name_nocase ON categories (name COLLATE NOCASE)")

    execute("""
    CREATE TABLE IF NOT EXISTS category_rules (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      category_id INTEGER NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
      priority INTEGER NOT NULL DEFAULT 100,
      match_field TEXT NOT NULL CHECK (match_field IN ('counterparty','remittance','any')),
      match_type TEXT NOT NULL CHECK (match_type IN ('contains','regex','exact')),
      pattern TEXT NOT NULL,
      direction TEXT CHECK (direction IN ('in','out')),
      min_cents INTEGER,
      max_cents INTEGER,
      account_uid TEXT,
      enabled INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_rules_category ON category_rules (category_id)")
    execute("CREATE INDEX IF NOT EXISTS idx_rules_enabled ON category_rules (priority, id) WHERE enabled = 1")

    execute("""
    CREATE TABLE IF NOT EXISTS transaction_category (
      account_uid TEXT NOT NULL,
      entry_reference TEXT NOT NULL,
      category_id INTEGER NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
      source TEXT NOT NULL CHECK (source IN ('rule','manual')),
      rule_id INTEGER REFERENCES category_rules(id) ON DELETE SET NULL,
      assigned_at TEXT NOT NULL,
      PRIMARY KEY (account_uid, entry_reference),
      FOREIGN KEY (account_uid, entry_reference)
        REFERENCES transactions(account_uid, entry_reference) ON DELETE CASCADE
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_txncat_category ON transaction_category (category_id)")
    execute("CREATE INDEX IF NOT EXISTS idx_txncat_rule ON transaction_category (rule_id)")

    execute("""
    CREATE TABLE IF NOT EXISTS merchant_aliases (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      match_type TEXT NOT NULL CHECK (match_type IN ('contains','regex','exact')),
      pattern TEXT NOT NULL,
      canonical TEXT NOT NULL,
      priority INTEGER NOT NULL DEFAULT 100,
      enabled INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_aliases_enabled ON merchant_aliases (priority, id) WHERE enabled = 1")
  end

  def down do
    for t <- ~w(merchant_aliases transaction_category category_rules categories nudges job_runs jobs balances_history transactions accounts sessions banks) do
      execute("DROP TABLE IF EXISTS #{t}")
    end
  end
end
