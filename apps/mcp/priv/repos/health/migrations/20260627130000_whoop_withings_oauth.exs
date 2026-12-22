defmodule Mcp.Repos.Health.Migrations.WhoopWithingsOauth do
  use Ecto.Migration

  # Whoop/Withings sync adapters, ported into Mcp.Health. Adds the token stores,
  # the OAuth CSRF-state tables, and the cross-source sync_state ledger. Schema is
  # BYTE-IDENTICAL to the predecessor's tables (unix-millisecond timestamps,
  # single-row token tables with id=1 CHECK) so adopting the live health.db in
  # place is a no-op — CREATE TABLE IF NOT EXISTS leaves an existing file untouched.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS sync_state (
      source TEXT NOT NULL,
      resource_type TEXT NOT NULL,
      last_run_at INTEGER,
      last_success_at INTEGER,
      last_error TEXT,
      last_row_count INTEGER,
      PRIMARY KEY (source, resource_type)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS whoop_tokens (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      access_token TEXT NOT NULL,
      refresh_token TEXT NOT NULL,
      expires_at INTEGER NOT NULL,
      scope TEXT,
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS whoop_oauth_state (
      state TEXT PRIMARY KEY,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      expires_at INTEGER NOT NULL
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_whoop_oauth_state_expires_at ON whoop_oauth_state(expires_at)"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS withings_tokens (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      access_token TEXT NOT NULL,
      refresh_token TEXT NOT NULL,
      expires_at INTEGER NOT NULL,
      scope TEXT,
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS withings_oauth_state (
      state TEXT PRIMARY KEY,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      expires_at INTEGER NOT NULL
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_withings_oauth_state_expires_at ON withings_oauth_state(expires_at)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS whoop_tokens")
    execute("DROP TABLE IF EXISTS whoop_oauth_state")
    execute("DROP TABLE IF EXISTS withings_tokens")
    execute("DROP TABLE IF EXISTS withings_oauth_state")
    # sync_state is shared bookkeeping — leave it in place.
  end
end
