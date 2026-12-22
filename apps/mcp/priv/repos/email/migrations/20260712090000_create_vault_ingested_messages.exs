defmodule Mcp.Repos.Email.Migrations.CreateVaultIngestedMessages do
  use Ecto.Migration

  # Idempotency log for the vault-ingest sweep: one row per scanned message in
  # the owner-configured ingest folder (the mailbox itself is never mutated —
  # reads are EXAMINE-only). Additive / IF NOT EXISTS per the adoption rule.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS vault_ingested_messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      mailbox TEXT NOT NULL,
      message_key TEXT NOT NULL,
      subject TEXT,
      from_addr TEXT,
      attachments INTEGER NOT NULL DEFAULT 0,
      ingested INTEGER NOT NULL DEFAULT 0,
      duplicates INTEGER NOT NULL DEFAULT 0,
      skipped INTEGER NOT NULL DEFAULT 0,
      errors TEXT,
      doc_ids TEXT,
      swept_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS idx_vault_ingested_messages_key
    ON vault_ingested_messages (mailbox, message_key)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS vault_ingested_messages")
  end
end
