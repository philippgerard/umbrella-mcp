defmodule Mcp.Repos.Health.Migrations.AddWhoopJournalImport do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS whoop_journal_import_files (
      sha256 TEXT PRIMARY KEY,
      filename TEXT,
      byte_size INTEGER NOT NULL,
      rows_read INTEGER NOT NULL DEFAULT 0,
      rows_valid INTEGER NOT NULL DEFAULT 0,
      rows_invalid INTEGER NOT NULL DEFAULT 0,
      rows_duplicates INTEGER NOT NULL DEFAULT 0,
      rows_conflicts INTEGER NOT NULL DEFAULT 0,
      cycles_inserted INTEGER NOT NULL DEFAULT 0,
      cycles_updated INTEGER NOT NULL DEFAULT 0,
      questions_inserted INTEGER NOT NULL DEFAULT 0,
      questions_updated INTEGER NOT NULL DEFAULT 0,
      unmapped_questions INTEGER NOT NULL DEFAULT 0,
      imported_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS whoop_journal_cycles (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_cycle_key TEXT NOT NULL,
      cycle_start_at TEXT NOT NULL,
      cycle_end_at TEXT,
      timezone_offset_seconds INTEGER,
      local_date TEXT NOT NULL,
      note TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (source_cycle_key)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_whoop_journal_cycles_local_date ON whoop_journal_cycles(local_date)"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS whoop_journal_responses (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      cycle_id INTEGER NOT NULL REFERENCES whoop_journal_cycles(id) ON DELETE CASCADE,
      behavior_key TEXT NOT NULL,
      raw_question TEXT NOT NULL,
      answer INTEGER NOT NULL CHECK (answer IN (0, 1)),
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (cycle_id, behavior_key)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_whoop_journal_responses_behavior_key ON whoop_journal_responses(behavior_key)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS whoop_journal_responses")
    execute("DROP TABLE IF EXISTS whoop_journal_cycles")
    execute("DROP TABLE IF EXISTS whoop_journal_import_files")
  end
end
