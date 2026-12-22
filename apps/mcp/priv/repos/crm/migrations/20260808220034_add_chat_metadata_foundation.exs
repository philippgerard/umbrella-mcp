defmodule Mcp.Repos.Crm.Migrations.AddChatMetadataFoundation do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS crm_chat_source_instances (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL DEFAULT 'beeper',
      installation_hash TEXT NOT NULL,
      account_hash TEXT NOT NULL,
      last_sequence INTEGER NOT NULL DEFAULT 0,
      coverage_from_utc TEXT,
      coverage_to_utc TEXT,
      coverage_complete INTEGER NOT NULL DEFAULT 0,
      last_success_at TEXT,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now')),
      CHECK (source = 'beeper'),
      CHECK (last_sequence >= 0),
      CHECK (coverage_complete IN (0, 1)),
      UNIQUE (source, installation_hash, account_hash)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_external_identities (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      account_hash TEXT NOT NULL,
      network TEXT NOT NULL,
      peer_hash TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'candidate',
      contact_uid TEXT,
      observed_display_name TEXT,
      phone_e164 TEXT,
      email TEXT,
      username TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      first_seen_at TEXT NOT NULL,
      last_seen_at TEXT NOT NULL,
      confirmed_at TEXT,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now')),
      CHECK (network IN ('signal', 'telegram', 'whatsapp')),
      CHECK (status IN ('candidate', 'confirmed', 'ignored')),
      CHECK (revision >= 1),
      CHECK (
        (status = 'confirmed' AND contact_uid IS NOT NULL AND confirmed_at IS NOT NULL) OR
        (status != 'confirmed' AND contact_uid IS NULL AND confirmed_at IS NULL)
      ),
      UNIQUE (account_hash, network, peer_hash)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_external_identities_status
    ON crm_external_identities(status, last_seen_at DESC, id DESC)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_external_identities_contact
    ON crm_external_identities(contact_uid, status)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_chat_activity_days (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      identity_id INTEGER NOT NULL REFERENCES crm_external_identities(id) ON DELETE CASCADE,
      local_date TEXT NOT NULL,
      bucket_timezone TEXT NOT NULL,
      first_at_utc TEXT,
      last_at_utc TEXT,
      inbound_count INTEGER NOT NULL,
      outbound_count INTEGER NOT NULL,
      deleted INTEGER NOT NULL DEFAULT 0,
      accepted_order INTEGER NOT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now')),
      CHECK (inbound_count >= 0),
      CHECK (outbound_count >= 0),
      CHECK (deleted IN (0, 1)),
      CHECK (accepted_order >= 1),
      CHECK (
        (deleted = 0 AND inbound_count + outbound_count > 0 AND
         first_at_utc IS NOT NULL AND last_at_utc IS NOT NULL AND first_at_utc <= last_at_utc) OR
        (deleted = 1 AND inbound_count = 0 AND outbound_count = 0 AND
         first_at_utc IS NULL AND last_at_utc IS NULL)
      ),
      UNIQUE (identity_id, local_date)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_chat_activity_days_date
    ON crm_chat_activity_days(local_date DESC, identity_id)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_chat_ingest_batches (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      receipt_id TEXT NOT NULL UNIQUE,
      source_instance_id INTEGER NOT NULL REFERENCES crm_chat_source_instances(id) ON DELETE CASCADE,
      batch_hash TEXT NOT NULL,
      schema_version INTEGER NOT NULL,
      sequence INTEGER NOT NULL,
      payload_hash TEXT NOT NULL,
      timezone TEXT NOT NULL,
      coverage_from_utc TEXT NOT NULL,
      coverage_to_utc TEXT NOT NULL,
      coverage_complete INTEGER NOT NULL,
      identity_count INTEGER NOT NULL,
      activity_day_count INTEGER NOT NULL,
      accepted_at TEXT NOT NULL DEFAULT (datetime('now')),
      CHECK (sequence >= 1),
      CHECK (schema_version = 1),
      CHECK (coverage_complete IN (0, 1)),
      CHECK (identity_count >= 0),
      CHECK (activity_day_count >= 0),
      UNIQUE (source_instance_id, batch_hash),
      UNIQUE (source_instance_id, sequence)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_crm_chat_ingest_batches_accepted
    ON crm_chat_ingest_batches(accepted_at DESC)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS crm_external_identity_tombstones (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      account_hash TEXT NOT NULL,
      network TEXT NOT NULL,
      peer_hash TEXT NOT NULL,
      reason TEXT NOT NULL DEFAULT 'contact_forgotten',
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      CHECK (network IN ('signal', 'telegram', 'whatsapp')),
      CHECK (reason = 'contact_forgotten'),
      UNIQUE (account_hash, network, peer_hash)
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS crm_external_identity_tombstones")
    execute("DROP INDEX IF EXISTS idx_crm_chat_ingest_batches_accepted")
    execute("DROP TABLE IF EXISTS crm_chat_ingest_batches")
    execute("DROP INDEX IF EXISTS idx_crm_chat_activity_days_date")
    execute("DROP TABLE IF EXISTS crm_chat_activity_days")
    execute("DROP INDEX IF EXISTS idx_crm_external_identities_contact")
    execute("DROP INDEX IF EXISTS idx_crm_external_identities_status")
    execute("DROP TABLE IF EXISTS crm_external_identities")
    execute("DROP TABLE IF EXISTS crm_chat_source_instances")
  end
end
