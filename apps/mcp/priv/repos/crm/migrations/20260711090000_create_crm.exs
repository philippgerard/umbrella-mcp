defmodule Mcp.Repos.Crm.Migrations.CreateCrm do
  use Ecto.Migration

  # New context (no adopted TS database), but keeps the house IF NOT EXISTS +
  # cumulative-schema convention so the production file survives redeploys and
  # future changes stay additive.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS crm_contacts (
      uid TEXT PRIMARY KEY,
      display_name TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_interactions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      contact_uid TEXT NOT NULL,
      kind TEXT NOT NULL,
      summary TEXT NOT NULL,
      occurred_on TEXT NOT NULL,
      source TEXT NOT NULL DEFAULT 'manual',
      created_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_interactions_contact
    ON crm_interactions(contact_uid, occurred_on DESC)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_interactions_date
    ON crm_interactions(occurred_on DESC)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_notes (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      contact_uid TEXT NOT NULL,
      body TEXT NOT NULL,
      pinned INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_notes_contact
    ON crm_notes(contact_uid, pinned DESC, updated_at DESC)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_cadences (
      contact_uid TEXT PRIMARY KEY,
      interval_days INTEGER NOT NULL,
      snoozed_until TEXT,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_tags (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      contact_uid TEXT NOT NULL,
      tag TEXT NOT NULL
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS crm_tags_contact_uid_tag_index
    ON crm_tags(contact_uid, tag)
    """)

    # FTS5 over interaction summaries + note bodies (same tokenizer + external
    # content + trigger pattern as the logbook).
    execute("""
    CREATE VIRTUAL TABLE IF NOT EXISTS crm_interactions_fts USING fts5(
      summary,
      content='crm_interactions',
      content_rowid='id',
      tokenize='porter unicode61 remove_diacritics 2'
    )
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS crm_interactions_ai AFTER INSERT ON crm_interactions BEGIN
      INSERT INTO crm_interactions_fts(rowid, summary) VALUES (new.id, new.summary);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS crm_interactions_ad AFTER DELETE ON crm_interactions BEGIN
      INSERT INTO crm_interactions_fts(crm_interactions_fts, rowid, summary) VALUES('delete', old.id, old.summary);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS crm_interactions_au AFTER UPDATE OF summary ON crm_interactions BEGIN
      INSERT INTO crm_interactions_fts(crm_interactions_fts, rowid, summary) VALUES('delete', old.id, old.summary);
      INSERT INTO crm_interactions_fts(rowid, summary) VALUES (new.id, new.summary);
    END
    """)

    execute("""
    CREATE VIRTUAL TABLE IF NOT EXISTS crm_notes_fts USING fts5(
      body,
      content='crm_notes',
      content_rowid='id',
      tokenize='porter unicode61 remove_diacritics 2'
    )
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS crm_notes_ai AFTER INSERT ON crm_notes BEGIN
      INSERT INTO crm_notes_fts(rowid, body) VALUES (new.id, new.body);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS crm_notes_ad AFTER DELETE ON crm_notes BEGIN
      INSERT INTO crm_notes_fts(crm_notes_fts, rowid, body) VALUES('delete', old.id, old.body);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS crm_notes_au AFTER UPDATE OF body ON crm_notes BEGIN
      INSERT INTO crm_notes_fts(crm_notes_fts, rowid, body) VALUES('delete', old.id, old.body);
      INSERT INTO crm_notes_fts(rowid, body) VALUES (new.id, new.body);
    END
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS crm_notes_au")
    execute("DROP TRIGGER IF EXISTS crm_notes_ad")
    execute("DROP TRIGGER IF EXISTS crm_notes_ai")
    execute("DROP TABLE IF EXISTS crm_notes_fts")
    execute("DROP TRIGGER IF EXISTS crm_interactions_au")
    execute("DROP TRIGGER IF EXISTS crm_interactions_ad")
    execute("DROP TRIGGER IF EXISTS crm_interactions_ai")
    execute("DROP TABLE IF EXISTS crm_interactions_fts")
    execute("DROP TABLE IF EXISTS crm_tags")
    execute("DROP TABLE IF EXISTS crm_cadences")
    execute("DROP TABLE IF EXISTS crm_notes")
    execute("DROP TABLE IF EXISTS crm_interactions")
    execute("DROP TABLE IF EXISTS crm_contacts")
  end
end
