defmodule Mcp.Repos.Health.Migrations.AddHealthSyncCursors do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS health_sync_cursors (
      connector TEXT NOT NULL CHECK (length(connector) BETWEEN 1 AND 80),
      connection_id TEXT NOT NULL CHECK (length(connection_id) BETWEEN 1 AND 256),
      resource_kind TEXT NOT NULL CHECK (length(resource_kind) BETWEEN 1 AND 120),
      cursor_value INTEGER NOT NULL CHECK (cursor_value >= 0),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      PRIMARY KEY (connector, connection_id, resource_kind)
    )
    """)
  end

  # A cursor is harmless to older code and prevents an accidental full replay
  # after a code rollback, so this migration is intentionally forward-only.
  def down, do: :ok
end
