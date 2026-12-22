defmodule Mcp.Repos.Parqet.Migrations.CreateParqet do
  use Ecto.Migration

  # The predecessor's schema in its FINAL state (post migrations 0001-0005). The
  # `holdings` table folds in the 0004 liability columns (linked_holding_id, rate,
  # principal) inline; CHECK constraints are preserved verbatim. IF NOT EXISTS so
  # the live parqet.db can be adopted in place (§6 data-continuity).
  #
  # The local DB is the system of record; Parqet Connect is a deferred downstream
  # push view. The parqet_tokens / parqet_oauth_state / parqet_token_health tables
  # (outbound OAuth) are intentionally omitted until the push layer is wired; they
  # remain untouched if present in an adopted file.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS portfolios (
      id                  TEXT PRIMARY KEY,
      name                TEXT NOT NULL,
      base_currency       TEXT NOT NULL DEFAULT 'EUR',
      external_id         TEXT NOT NULL UNIQUE,
      parqet_portfolio_id TEXT,
      archived            INTEGER NOT NULL DEFAULT 0,
      created_at          TEXT NOT NULL,
      updated_at          TEXT NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS holdings (
      id                TEXT PRIMARY KEY,
      portfolio_id      TEXT NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
      kind              TEXT NOT NULL CHECK (kind IN ('security','commodity','custom','real_estate','cash')),
      name              TEXT NOT NULL,
      isin              TEXT,
      symbol            TEXT,
      metal             TEXT CHECK (metal IN ('gold','silver','platinum','palladium')),
      commodity_amount  REAL,
      commodity_purity  REAL,
      commodity_unit    TEXT CHECK (commodity_unit IN ('oz.tr.','g')),
      asset_product     TEXT CHECK (asset_product IN ('private_equity','p2p','insurance','material_asset','other')),
      currency          TEXT,
      metadata          TEXT,
      external_id       TEXT NOT NULL,
      parqet_holding_id TEXT,
      archived          INTEGER NOT NULL DEFAULT 0,
      created_at        TEXT NOT NULL,
      updated_at        TEXT NOT NULL,
      linked_holding_id TEXT REFERENCES holdings(id),
      rate              REAL,
      principal         REAL,
      UNIQUE (portfolio_id, external_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_holdings_portfolio ON holdings(portfolio_id)")
    execute("CREATE INDEX IF NOT EXISTS idx_holdings_linked ON holdings(linked_holding_id)")

    execute("""
    CREATE TABLE IF NOT EXISTS activities (
      id                    TEXT PRIMARY KEY,
      portfolio_id          TEXT NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
      holding_id            TEXT REFERENCES holdings(id) ON DELETE CASCADE,
      type                  TEXT NOT NULL CHECK (type IN (
                              'buy','sell','dividend','interest','transfer_in',
                              'transfer_out','fees_taxes','deposit','withdrawal')),
      datetime              TEXT NOT NULL,
      shares                REAL NOT NULL DEFAULT 1,
      price                 REAL NOT NULL DEFAULT 0,
      fee                   REAL NOT NULL DEFAULT 0,
      tax                   REAL NOT NULL DEFAULT 0,
      currency              TEXT NOT NULL DEFAULT 'EUR',
      description           TEXT,
      broker                TEXT,
      asset_identifier_type TEXT,
      isin                  TEXT,
      symbol                TEXT,
      external_id           TEXT NOT NULL,
      voided                INTEGER NOT NULL DEFAULT 0,
      parqet_pushed_at      TEXT,
      created_at            TEXT NOT NULL,
      updated_at            TEXT NOT NULL,
      UNIQUE (portfolio_id, external_id)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_activities_portfolio ON activities(portfolio_id, datetime)"
    )

    execute("CREATE INDEX IF NOT EXISTS idx_activities_holding ON activities(holding_id)")

    execute(
      "CREATE INDEX IF NOT EXISTS idx_activities_unpushed ON activities(portfolio_id, parqet_pushed_at)"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS quotes (
      id               TEXT PRIMARY KEY,
      holding_id       TEXT NOT NULL REFERENCES holdings(id) ON DELETE CASCADE,
      datetime         TEXT NOT NULL,
      price            REAL NOT NULL,
      currency         TEXT NOT NULL DEFAULT 'EUR',
      external_id      TEXT NOT NULL,
      voided           INTEGER NOT NULL DEFAULT 0,
      parqet_pushed_at TEXT,
      created_at       TEXT NOT NULL,
      updated_at       TEXT NOT NULL,
      UNIQUE (holding_id, external_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_quotes_holding ON quotes(holding_id, datetime)")

    execute("""
    CREATE TABLE IF NOT EXISTS sync_log (
      id           INTEGER PRIMARY KEY AUTOINCREMENT,
      portfolio_id TEXT,
      operation    TEXT NOT NULL,
      status       TEXT NOT NULL,
      detail       TEXT,
      created_at   TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_sync_log_created ON sync_log(created_at DESC)")

    execute("""
    CREATE TABLE IF NOT EXISTS rent_schedules (
      id           TEXT PRIMARY KEY,
      portfolio_id TEXT NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
      holding_id   TEXT NOT NULL REFERENCES holdings(id) ON DELETE CASCADE,
      amount       REAL NOT NULL,
      currency     TEXT NOT NULL DEFAULT 'EUR',
      day_of_month INTEGER NOT NULL DEFAULT 1 CHECK (day_of_month BETWEEN 1 AND 28),
      start_date   TEXT NOT NULL,
      end_date     TEXT,
      income_type  TEXT NOT NULL DEFAULT 'dividend' CHECK (income_type IN ('dividend','interest')),
      description  TEXT,
      status       TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','paused','ended')),
      last_period  TEXT,
      created_at   TEXT NOT NULL,
      updated_at   TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_rent_schedules_status ON rent_schedules(status)")
    execute("CREATE INDEX IF NOT EXISTS idx_rent_schedules_holding ON rent_schedules(holding_id)")

    execute("""
    CREATE TABLE IF NOT EXISTS parqet_views (
      id                  INTEGER PRIMARY KEY AUTOINCREMENT,
      local_portfolio_id  TEXT NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
      parqet_portfolio_id TEXT NOT NULL,
      status              TEXT NOT NULL DEFAULT 'active'
                            CHECK (status IN ('active','superseded','deleted')),
      created_at          TEXT NOT NULL,
      superseded_at       TEXT,
      UNIQUE (parqet_portfolio_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_parqet_views_status ON parqet_views(status)")
  end

  def down do
    execute("DROP TABLE IF EXISTS parqet_views")
    execute("DROP TABLE IF EXISTS rent_schedules")
    execute("DROP TABLE IF EXISTS sync_log")
    execute("DROP TABLE IF EXISTS quotes")
    execute("DROP TABLE IF EXISTS activities")
    execute("DROP TABLE IF EXISTS holdings")
    execute("DROP TABLE IF EXISTS portfolios")
  end
end
