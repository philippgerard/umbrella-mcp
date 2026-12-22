defmodule Mcp.Repos.Insights.Migrations.CreatePatternScanTasks do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS pattern_scan_tasks (
      id TEXT PRIMARY KEY NOT NULL,
      scan_request_id INTEGER NOT NULL REFERENCES pattern_scan_requests(id) ON DELETE CASCADE,
      owner_key TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      cancelled_at INTEGER
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS pattern_scan_tasks_owner_scan
      ON pattern_scan_tasks(owner_key, scan_request_id) WHERE cancelled_at IS NULL
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS pattern_scan_tasks_created ON pattern_scan_tasks(created_at)
    """)
  end

  def down, do: drop_if_exists(table(:pattern_scan_tasks))
end
