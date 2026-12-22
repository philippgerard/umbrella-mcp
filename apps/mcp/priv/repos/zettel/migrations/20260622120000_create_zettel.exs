defmodule Mcp.Repos.Zettel.Migrations.CreateZettel do
  use Ecto.Migration

  # Byte-for-byte the predecessor's schema, IF NOT EXISTS so the live
  # SQLite file can be adopted in place (§6 data-continuity).
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS notes (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      from_agent TEXT NOT NULL,
      to_agent TEXT NOT NULL,
      content TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      read_by TEXT NOT NULL DEFAULT '[]',
      kept_by TEXT NOT NULL DEFAULT '[]',
      discarded_by TEXT NOT NULL DEFAULT '[]'
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_notes_to ON notes(to_agent)")
    execute("CREATE INDEX IF NOT EXISTS idx_notes_created ON notes(created_at DESC)")

    execute("""
    CREATE TABLE IF NOT EXISTS documents (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      key TEXT NOT NULL,
      version INTEGER NOT NULL,
      content TEXT NOT NULL,
      changed_by TEXT NOT NULL,
      change_note TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_doc_key_version ON documents(key, version)")
    execute("CREATE INDEX IF NOT EXISTS idx_doc_key ON documents(key)")
  end

  def down do
    execute("DROP TABLE IF EXISTS documents")
    execute("DROP TABLE IF EXISTS notes")
  end
end
