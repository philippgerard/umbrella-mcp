defmodule Mcp.Repos.Health.Migrations.CreateProviderRefreshState do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS provider_refresh_state (
      provider TEXT PRIMARY KEY,
      state TEXT NOT NULL CHECK (state IN ('in_flight', 'reauthorization_required')),
      attempt_id TEXT NOT NULL,
      token_fingerprint TEXT NOT NULL,
      reason TEXT,
      started_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS provider_refresh_state")
  end
end
