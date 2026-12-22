defmodule Mcp.Repos.Logbook.Migrations.CreateLogbook do
  use Ecto.Migration

  # Schema is byte-for-byte the predecessor's schema, with IF NOT EXISTS so the
  # live SQLite file can be adopted in place (§6 data-continuity) and this
  # migration is a no-op on it.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS log_entries (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      agent TEXT NOT NULL,
      content TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      log_date TEXT NOT NULL DEFAULT (date('now'))
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_log_agent_date ON log_entries(agent, log_date DESC)")

    execute("""
    CREATE VIRTUAL TABLE IF NOT EXISTS log_entries_fts USING fts5(
      content,
      content='log_entries',
      content_rowid='id',
      tokenize='porter unicode61 remove_diacritics 2'
    )
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS log_entries_ai AFTER INSERT ON log_entries BEGIN
      INSERT INTO log_entries_fts(rowid, content) VALUES (new.id, new.content);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS log_entries_ad AFTER DELETE ON log_entries BEGIN
      INSERT INTO log_entries_fts(log_entries_fts, rowid, content) VALUES('delete', old.id, old.content);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS log_entries_au AFTER UPDATE OF content ON log_entries BEGIN
      INSERT INTO log_entries_fts(log_entries_fts, rowid, content) VALUES('delete', old.id, old.content);
      INSERT INTO log_entries_fts(rowid, content) VALUES (new.id, new.content);
    END
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS log_entries_au")
    execute("DROP TRIGGER IF EXISTS log_entries_ad")
    execute("DROP TRIGGER IF EXISTS log_entries_ai")
    execute("DROP TABLE IF EXISTS log_entries_fts")
    execute("DROP TABLE IF EXISTS log_entries")
  end
end
