defmodule Mcp.Repos.Logbook.Migrations.CreateLogbookLinksAndProvenance do
  use Ecto.Migration

  # Additive companions to the adopted `log_entries` table. Entries stay
  # immutable: a correction or resolution is a separate link row pointing from
  # the later entry to the earlier one, and provenance is a separate row per
  # newly written entry. Neither table alters `log_entries`, its FTS table, or
  # its triggers, so the live database keeps working across deploys.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS log_entry_links (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      from_entry_id INTEGER NOT NULL,
      to_entry_id INTEGER NOT NULL,
      relation TEXT NOT NULL CHECK (relation IN ('corrects','resolves')),
      quote TEXT NULL,
      recorded_by TEXT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      UNIQUE (from_entry_id, to_entry_id, relation)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_log_entry_links_target ON log_entry_links(to_entry_id, relation)"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS log_entry_provenance (
      entry_id INTEGER PRIMARY KEY,
      connection_id TEXT,
      subject TEXT,
      created_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS log_entry_provenance")
    execute("DROP INDEX IF EXISTS idx_log_entry_links_target")
    execute("DROP TABLE IF EXISTS log_entry_links")
  end
end
