defmodule Mcp.Repos.Documents.Migrations.CreateDocuments do
  use Ecto.Migration

  # New context (no adopted TS database), but keeps the house IF NOT EXISTS +
  # cumulative-schema convention so the production file survives redeploys and
  # future changes stay additive.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS documents (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      sha256 TEXT NOT NULL,
      filename TEXT NOT NULL,
      content_type TEXT NOT NULL,
      byte_size INTEGER NOT NULL,
      page_count INTEGER,
      status TEXT NOT NULL DEFAULT 'received',
      stage TEXT,
      last_error TEXT,
      title TEXT,
      doc_date TEXT,
      correspondent TEXT,
      doctype TEXT,
      language TEXT,
      summary TEXT,
      ingest_source TEXT NOT NULL DEFAULT 'console',
      rel_path TEXT NOT NULL,
      ocr_model TEXT,
      deleted_at TEXT,
      inserted_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS documents_sha256_index ON documents(sha256)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_documents_status ON documents(status)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_documents_doctype ON documents(doctype)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS document_tags (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      document_id INTEGER NOT NULL,
      tag TEXT NOT NULL
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS document_tags_document_id_tag_index
    ON document_tags(document_id, tag)
    """)

    # FTS5 over the document METADATA (title/correspondent/summary/filename) —
    # same tokenizer + external-content + trigger pattern as crm/logbook. The
    # per-page OCR text gets its own FTS table when the pipeline lands.
    execute("""
    CREATE VIRTUAL TABLE IF NOT EXISTS documents_fts USING fts5(
      title, correspondent, summary, filename,
      content='documents',
      content_rowid='id',
      tokenize='porter unicode61 remove_diacritics 2'
    )
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS documents_ai AFTER INSERT ON documents BEGIN
      INSERT INTO documents_fts(rowid, title, correspondent, summary, filename)
      VALUES (new.id, new.title, new.correspondent, new.summary, new.filename);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS documents_ad AFTER DELETE ON documents BEGIN
      INSERT INTO documents_fts(documents_fts, rowid, title, correspondent, summary, filename)
      VALUES('delete', old.id, old.title, old.correspondent, old.summary, old.filename);
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS documents_au
    AFTER UPDATE OF title, correspondent, summary, filename ON documents BEGIN
      INSERT INTO documents_fts(documents_fts, rowid, title, correspondent, summary, filename)
      VALUES('delete', old.id, old.title, old.correspondent, old.summary, old.filename);
      INSERT INTO documents_fts(rowid, title, correspondent, summary, filename)
      VALUES (new.id, new.title, new.correspondent, new.summary, new.filename);
    END
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS documents_au")
    execute("DROP TRIGGER IF EXISTS documents_ad")
    execute("DROP TRIGGER IF EXISTS documents_ai")
    execute("DROP TABLE IF EXISTS documents_fts")
    execute("DROP TABLE IF EXISTS document_tags")
    execute("DROP TABLE IF EXISTS documents")
  end
end
