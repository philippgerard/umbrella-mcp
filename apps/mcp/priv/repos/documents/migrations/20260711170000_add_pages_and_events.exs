defmodule Mcp.Repos.Documents.Migrations.AddPagesAndEvents do
  use Ecto.Migration

  # Additive (IF NOT EXISTS): the OCR pipeline's per-page text + its audit log.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS document_pages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      document_id INTEGER NOT NULL,
      page_no INTEGER NOT NULL,
      markdown TEXT NOT NULL DEFAULT ''
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS document_pages_document_id_page_no_index
    ON document_pages(document_id, page_no)
    """)

    execute("""
    CREATE VIRTUAL TABLE IF NOT EXISTS document_pages_fts USING fts5(
      markdown,
      content='document_pages',
      content_rowid='id',
      tokenize='porter unicode61 remove_diacritics 2'
    )
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS document_pages_ai AFTER INSERT ON document_pages BEGIN
      INSERT INTO document_pages_fts(rowid, markdown) VALUES (new.id, new.markdown);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS document_pages_ad AFTER DELETE ON document_pages BEGIN
      INSERT INTO document_pages_fts(document_pages_fts, rowid, markdown)
      VALUES('delete', old.id, old.markdown);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS document_pages_au AFTER UPDATE OF markdown ON document_pages BEGIN
      INSERT INTO document_pages_fts(document_pages_fts, rowid, markdown)
      VALUES('delete', old.id, old.markdown);
      INSERT INTO document_pages_fts(rowid, markdown) VALUES (new.id, new.markdown);
    END
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS document_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      document_id INTEGER NOT NULL,
      stage TEXT NOT NULL,
      status TEXT NOT NULL,
      detail TEXT,
      duration_ms INTEGER,
      inserted_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_document_events_doc
    ON document_events(document_id, id DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS document_events")
    execute("DROP TRIGGER IF EXISTS document_pages_au")
    execute("DROP TRIGGER IF EXISTS document_pages_ad")
    execute("DROP TRIGGER IF EXISTS document_pages_ai")
    execute("DROP TABLE IF EXISTS document_pages_fts")
    execute("DROP TABLE IF EXISTS document_pages")
  end
end
