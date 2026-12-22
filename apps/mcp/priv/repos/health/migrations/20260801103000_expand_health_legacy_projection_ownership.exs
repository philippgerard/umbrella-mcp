defmodule Mcp.Repos.Health.Migrations.ExpandHealthLegacyProjectionOwnership do
  use Ecto.Migration

  def up do
    # A forward-only `down/0` removes only Ecto's migration ledger entry. Drop
    # this migration-owned staging table so re-applying the migration remains
    # deterministic without ever dropping the final ownership data first.
    execute("DROP TABLE IF EXISTS health_legacy_projection_ownership_v2")

    execute("""
    CREATE TABLE health_legacy_projection_ownership_v2 (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      target_kind TEXT NOT NULL CHECK (target_kind IN (
        'activity_event','biometric_daily','body_composition','vital_measurement'
      )),
      target_source TEXT NOT NULL CHECK (length(target_source) BETWEEN 1 AND 80),
      target_event_id TEXT NOT NULL CHECK (length(target_event_id) BETWEEN 1 AND 512),
      source_instance_id INTEGER NOT NULL REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      owner_key TEXT NOT NULL CHECK (length(owner_key) BETWEEN 1 AND 512),
      input_hash TEXT NOT NULL CHECK (length(input_hash) = 64),
      target_row_hash TEXT NOT NULL CHECK (length(target_row_hash) = 64),
      mapping_version INTEGER NOT NULL CHECK (mapping_version > 0),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (target_kind, target_source, target_event_id)
    )
    """)

    execute("""
    INSERT INTO health_legacy_projection_ownership_v2 (
      id, target_kind, target_source, target_event_id, source_instance_id,
      owner_key, input_hash, target_row_hash, mapping_version, created_at, updated_at
    )
    SELECT
      id, target_kind, target_source, target_event_id, source_instance_id,
      owner_key, input_hash, target_row_hash, mapping_version, created_at, updated_at
    FROM health_legacy_projection_ownership
    """)

    execute("DROP TABLE health_legacy_projection_ownership")

    execute(
      "ALTER TABLE health_legacy_projection_ownership_v2 RENAME TO health_legacy_projection_ownership"
    )

    execute("""
    CREATE INDEX IF NOT EXISTS idx_health_legacy_ownership_source
    ON health_legacy_projection_ownership(source_instance_id, owner_key)
    """)
  end

  # Compatibility ownership protects adopted Health history. A code rollback
  # must not discard that ownership or make normalized writes unsafe.
  def down do
    :ok
  end
end
