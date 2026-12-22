defmodule Mcp.Repos.Approvals.Migrations.CreateAutoPolicies do
  use Ecto.Migration

  # Delegated auto-execution policies (owner decision 2026-06-23): a trusted
  # connection may execute a specific sensitive tool WITHOUT per-action approval,
  # within owner-set bounds. Granting a policy is itself passkey-gated; this table
  # only records the standing authorization. Unconfigured = fail-safe (approval).
  # constraints_json holds the OPTIONAL limits: per_action_cap, daily_count_cap,
  # daily_notional_cap, allowlist (all nullable, enforced only when set).
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS auto_policies (
      id               TEXT PRIMARY KEY,
      connection_id    TEXT NOT NULL,   -- the OAuth client_id this authorizes
      tool             TEXT NOT NULL,   -- e.g. "alpaca.place_stock_order"
      enabled          INTEGER NOT NULL DEFAULT 1,
      constraints_json TEXT,
      expires_at       INTEGER,         -- nullable: expiry is opt-in per policy
      created_at       INTEGER NOT NULL,
      created_by       TEXT,            -- webauthn:<cred_id> (the granting ceremony)
      revoked          INTEGER NOT NULL DEFAULT 0,
      revoked_at       INTEGER
      -- no UNIQUE(connection_id, tool): a grant supersedes by revoking the prior
      -- active row and inserting a new one, so revoked history is retained.
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_auto_policies_lookup ON auto_policies(connection_id, tool, enabled, revoked)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS auto_policies")
  end
end
