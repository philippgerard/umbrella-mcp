defmodule Mcp.Repos.Health.Migrations.AddProviderNeutralHealthFoundation do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS health_source_instances (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_ref TEXT NOT NULL UNIQUE CHECK (length(source_ref) = 32),
      connector TEXT NOT NULL CHECK (length(connector) BETWEEN 1 AND 80),
      connection_id TEXT NOT NULL CHECK (length(connection_id) BETWEEN 1 AND 256),
      status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','disabled')),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (connector, connection_id)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_ingest_batches (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      transport_kind TEXT NOT NULL CHECK (transport_kind IN (
        'manual','device_push','cloud_pull','cloud_webhook','file_import','legacy'
      )),
      idempotency_key TEXT NOT NULL CHECK (length(idempotency_key) BETWEEN 1 AND 256),
      schema_version INTEGER NOT NULL CHECK (schema_version > 0),
      payload_hash TEXT NOT NULL CHECK (length(payload_hash) = 64),
      projection_mode TEXT NOT NULL DEFAULT 'live' CHECK (projection_mode IN (
        'live','historical_backfill','recovery_backfill','reprojection'
      )),
      status TEXT NOT NULL CHECK (status IN ('accepted','projected','failed')),
      object_count INTEGER NOT NULL CHECK (object_count >= 0),
      projected_count INTEGER NOT NULL DEFAULT 0 CHECK (projected_count >= 0),
      unmapped_count INTEGER NOT NULL DEFAULT 0 CHECK (unmapped_count >= 0),
      attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
      failure_phase TEXT,
      failure_code TEXT,
      accepted_at INTEGER NOT NULL,
      projected_at INTEGER,
      failed_at INTEGER,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_instance_id, transport_kind, idempotency_key),
      CHECK (failure_phase IS NULL OR length(failure_phase) <= 80),
      CHECK (failure_code IS NULL OR length(failure_code) <= 120)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_source_objects (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      accepted_batch_id INTEGER NOT NULL REFERENCES health_ingest_batches(id) ON DELETE RESTRICT,
      resource_kind TEXT NOT NULL CHECK (length(resource_kind) BETWEEN 1 AND 120),
      external_id TEXT NOT NULL CHECK (length(external_id) BETWEEN 1 AND 512),
      revision INTEGER NOT NULL CHECK (revision > 0),
      provider_revision TEXT CHECK (provider_revision IS NULL OR length(provider_revision) <= 256),
      mapping_version INTEGER NOT NULL CHECK (mapping_version > 0),
      operation TEXT NOT NULL CHECK (operation IN ('upsert','delete')),
      producer TEXT CHECK (producer IS NULL OR length(producer) BETWEEN 1 AND 120),
      device_id TEXT NOT NULL DEFAULT '' CHECK (length(device_id) <= 256),
      device_model TEXT CHECK (device_model IS NULL OR length(device_model) <= 256),
      lineage_key TEXT CHECK (lineage_key IS NULL OR length(lineage_key) <= 512),
      started_at TEXT,
      ended_at TEXT,
      local_date TEXT,
      time_semantics TEXT CHECK (time_semantics IS NULL OR time_semantics IN (
        'instant','interval','calendar_day','sleep_day','session','physiological_cycle'
      )),
      timezone TEXT CHECK (timezone IS NULL OR length(timezone) <= 80),
      source_hash TEXT NOT NULL CHECK (length(source_hash) = 64),
      payload_hash TEXT NOT NULL CHECK (length(payload_hash) = 64),
      envelope_json TEXT NOT NULL,
      unmapped_count INTEGER NOT NULL DEFAULT 0 CHECK (unmapped_count >= 0),
      projection_state TEXT NOT NULL DEFAULT 'accepted' CHECK (projection_state IN (
        'accepted','projected','superseded','tombstoned'
      )),
      is_current INTEGER NOT NULL DEFAULT 0 CHECK (is_current IN (0,1)),
      received_at INTEGER NOT NULL,
      projected_at INTEGER,
      tombstoned_at INTEGER,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_instance_id, resource_kind, external_id, revision, mapping_version),
      CHECK (operation = 'delete' OR producer IS NOT NULL),
      CHECK ((operation = 'delete' AND projection_state != 'projected') OR operation = 'upsert'),
      CHECK (is_current = 0 OR projection_state IN ('projected','tombstoned'))
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_ingest_batch_objects (
      batch_id INTEGER NOT NULL REFERENCES health_ingest_batches(id) ON DELETE CASCADE,
      source_object_id INTEGER NOT NULL REFERENCES health_source_objects(id) ON DELETE RESTRICT,
      ordinal INTEGER NOT NULL CHECK (ordinal >= 0),
      PRIMARY KEY (batch_id, source_object_id),
      UNIQUE (batch_id, ordinal)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_observations (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_object_id INTEGER NOT NULL REFERENCES health_source_objects(id) ON DELETE CASCADE,
      observation_key TEXT NOT NULL CHECK (length(observation_key) BETWEEN 1 AND 256),
      metric_id TEXT NOT NULL CHECK (length(metric_id) BETWEEN 1 AND 120),
      value REAL NOT NULL,
      unit TEXT NOT NULL CHECK (length(unit) BETWEEN 1 AND 40),
      method TEXT NOT NULL CHECK (length(method) BETWEEN 1 AND 80),
      started_at TEXT,
      ended_at TEXT,
      local_date TEXT NOT NULL CHECK (length(local_date) = 10),
      time_semantics TEXT NOT NULL CHECK (time_semantics IN (
        'instant','interval','calendar_day','sleep_day','session','physiological_cycle'
      )),
      completeness TEXT NOT NULL CHECK (completeness IN ('complete','partial','unknown','stale')),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_object_id, observation_key)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_sessions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_object_id INTEGER NOT NULL REFERENCES health_source_objects(id) ON DELETE CASCADE,
      session_key TEXT NOT NULL CHECK (length(session_key) BETWEEN 1 AND 256),
      session_kind TEXT NOT NULL CHECK (session_kind IN ('sleep','workout')),
      canonical_type TEXT NOT NULL CHECK (length(canonical_type) BETWEEN 1 AND 120),
      provider_type TEXT CHECK (provider_type IS NULL OR length(provider_type) <= 256),
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      local_date TEXT NOT NULL CHECK (length(local_date) = 10),
      time_semantics TEXT NOT NULL CHECK (time_semantics IN (
        'calendar_day','sleep_day','session','physiological_cycle'
      )),
      completeness TEXT NOT NULL CHECK (completeness IN ('complete','partial','unknown','stale')),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_object_id, session_key)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_session_segments (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      session_id INTEGER NOT NULL REFERENCES health_sessions(id) ON DELETE CASCADE,
      segment_key TEXT NOT NULL CHECK (length(segment_key) BETWEEN 1 AND 256),
      segment_kind TEXT NOT NULL CHECK (segment_kind IN ('sleep_stage','workout_interval')),
      canonical_label TEXT NOT NULL CHECK (length(canonical_label) BETWEEN 1 AND 120),
      provider_label TEXT CHECK (provider_label IS NULL OR length(provider_label) <= 256),
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (session_id, segment_key)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_provider_assessments (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_object_id INTEGER NOT NULL REFERENCES health_source_objects(id) ON DELETE CASCADE,
      assessment_key TEXT NOT NULL CHECK (length(assessment_key) BETWEEN 1 AND 256),
      assessment_id TEXT NOT NULL CHECK (length(assessment_id) BETWEEN 1 AND 120),
      state TEXT NOT NULL CHECK (state IN ('available','pending','unscorable','calibrating','unknown')),
      value REAL,
      unit TEXT NOT NULL CHECK (length(unit) BETWEEN 1 AND 40),
      period_start TEXT,
      period_end TEXT,
      local_date TEXT NOT NULL CHECK (length(local_date) = 10),
      time_semantics TEXT NOT NULL CHECK (time_semantics IN (
        'calendar_day','sleep_day','session','physiological_cycle'
      )),
      completeness TEXT NOT NULL CHECK (completeness IN ('complete','partial','unknown','stale')),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_object_id, assessment_key),
      CHECK (
        (state IN ('available','calibrating') AND value IS NOT NULL) OR
        (state NOT IN ('available','calibrating') AND value IS NULL)
      )
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_daily_projections (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      producer TEXT NOT NULL CHECK (length(producer) BETWEEN 1 AND 120),
      device_id TEXT NOT NULL DEFAULT '' CHECK (length(device_id) <= 256),
      metric_id TEXT NOT NULL CHECK (length(metric_id) BETWEEN 1 AND 120),
      method TEXT NOT NULL CHECK (length(method) BETWEEN 1 AND 80),
      local_date TEXT NOT NULL CHECK (length(local_date) = 10),
      time_semantics TEXT NOT NULL CHECK (time_semantics IN (
        'instant','interval','calendar_day','sleep_day','session','physiological_cycle'
      )),
      value REAL,
      unit TEXT NOT NULL CHECK (length(unit) BETWEEN 1 AND 40),
      completeness TEXT NOT NULL CHECK (completeness IN ('complete','partial','unknown','stale')),
      resolution_state TEXT NOT NULL DEFAULT 'resolved' CHECK (
        resolution_state IN ('resolved','lineage_conflict')
      ),
      lineage_conflict_group_count INTEGER NOT NULL DEFAULT 0 CHECK (
        lineage_conflict_group_count >= 0
      ),
      projector_version INTEGER NOT NULL CHECK (projector_version > 0),
      input_hash TEXT NOT NULL CHECK (length(input_hash) = 64),
      computed_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (
        source_instance_id, producer, device_id, metric_id, method,
        local_date, time_semantics, projector_version
      ),
      CHECK (
        (resolution_state = 'resolved' AND value IS NOT NULL AND lineage_conflict_group_count = 0)
        OR
        (resolution_state = 'lineage_conflict' AND value IS NULL AND lineage_conflict_group_count > 0)
      )
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_daily_projection_inputs (
      projection_id INTEGER NOT NULL REFERENCES health_daily_projections(id) ON DELETE CASCADE,
      source_object_id INTEGER NOT NULL REFERENCES health_source_objects(id) ON DELETE RESTRICT,
      PRIMARY KEY (projection_id, source_object_id)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_legacy_projection_ownership (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      target_kind TEXT NOT NULL CHECK (target_kind IN ('activity_event','biometric_daily')),
      target_source TEXT NOT NULL CHECK (length(target_source) BETWEEN 1 AND 80),
      target_event_id TEXT NOT NULL CHECK (length(target_event_id) BETWEEN 1 AND 512),
      source_instance_id INTEGER NOT NULL REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      owner_key TEXT NOT NULL CHECK (length(owner_key) BETWEEN 1 AND 512),
      input_hash TEXT NOT NULL CHECK (length(input_hash) = 64),
      target_row_hash TEXT NOT NULL CHECK (length(target_row_hash) = 64),
      mapping_version INTEGER NOT NULL CHECK (mapping_version > 0),
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (target_kind, target_source, target_event_id),
      UNIQUE (source_instance_id, owner_key)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_provider_backfills (
      provider TEXT NOT NULL CHECK (length(provider) BETWEEN 1 AND 80),
      version INTEGER NOT NULL CHECK (version > 0),
      connection_id TEXT NOT NULL CHECK (length(connection_id) BETWEEN 1 AND 256),
      status TEXT NOT NULL CHECK (status IN ('running','complete','failed')),
      processed_count INTEGER NOT NULL DEFAULT 0 CHECK (processed_count >= 0),
      error_count INTEGER NOT NULL DEFAULT 0 CHECK (error_count >= 0),
      last_error_code TEXT CHECK (last_error_code IS NULL OR length(last_error_code) <= 120),
      completed_at INTEGER,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      PRIMARY KEY (provider, version)
    )
    """)

    for statement <- [
          "CREATE INDEX IF NOT EXISTS idx_health_ingest_batches_status ON health_ingest_batches(status, accepted_at)",
          "CREATE INDEX IF NOT EXISTS idx_health_source_objects_lookup ON health_source_objects(source_instance_id, resource_kind, external_id, revision, mapping_version)",
          "CREATE UNIQUE INDEX IF NOT EXISTS idx_health_source_objects_current ON health_source_objects(source_instance_id, resource_kind, external_id) WHERE is_current = 1",
          "CREATE INDEX IF NOT EXISTS idx_health_source_objects_lineage ON health_source_objects(producer, lineage_key) WHERE lineage_key IS NOT NULL",
          "CREATE INDEX IF NOT EXISTS idx_health_observations_series ON health_observations(metric_id, local_date, time_semantics)",
          "CREATE INDEX IF NOT EXISTS idx_health_sessions_range ON health_sessions(session_kind, local_date)",
          "CREATE INDEX IF NOT EXISTS idx_health_assessments_day ON health_provider_assessments(assessment_id, local_date)",
          "CREATE INDEX IF NOT EXISTS idx_health_daily_projections_series ON health_daily_projections(metric_id, local_date, time_semantics)",
          "CREATE INDEX IF NOT EXISTS idx_health_legacy_ownership_source ON health_legacy_projection_ownership(source_instance_id, owner_key)",
          "CREATE INDEX IF NOT EXISTS idx_health_provider_backfills_status ON health_provider_backfills(status, updated_at)"
        ] do
      execute(statement)
    end
  end

  # Health source history is forward-only. Rolling this migration back must not
  # turn an operational code rollback into deletion of accepted health evidence.
  def down do
    :ok
  end
end
