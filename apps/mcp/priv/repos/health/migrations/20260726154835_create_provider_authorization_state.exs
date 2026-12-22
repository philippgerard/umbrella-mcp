defmodule Mcp.Repos.Health.Migrations.CreateProviderAuthorizationState do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS provider_authorization_state (
      provider TEXT PRIMARY KEY,
      authorization_version INTEGER NOT NULL,
      completed_sync_version INTEGER NOT NULL DEFAULT 0,
      authorized_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS provider_authorization_state")
  end
end
