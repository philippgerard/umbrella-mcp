defmodule Mcp.Repos.Health.Migrations.AddAppleHealthDerivedSleepSessions do
  use Ecto.Migration

  # Derived sleep sessions composed from raw HealthKit sleep-analysis samples.
  #
  # These are separate tables rather than rows in health_sessions for two
  # reasons. A composed session is built from many independent source objects,
  # while health_sessions requires exactly one owning object and is unique on
  # (source_object_id, session_key). And writing there would change the existing
  # health.get_sessions answers for WHOOP and Withings.
  #
  # The projector also carries its own version, independent of the daily
  # projector version, so composing sleep never forces the full rebuild of
  # health_daily_projections that a projector-version bump would require.
  #
  # window_date is an internal filter and ordering key that always exists.
  # sleep_day is the semantic wake-day claim and stays NULL when no participating
  # sample carried a canonical capture timezone, so an unknown timezone never
  # silently produces a day assignment.

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS health_apple_sleep_sessions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL
        REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      producer TEXT NOT NULL CHECK (length(producer) BETWEEN 1 AND 120),
      device_id TEXT NOT NULL DEFAULT '' CHECK (length(device_id) <= 256),
      session_key TEXT NOT NULL CHECK (length(session_key) BETWEEN 1 AND 256),
      window_date TEXT NOT NULL CHECK (length(window_date) = 10),
      sleep_day TEXT CHECK (sleep_day IS NULL OR length(sleep_day) = 10),
      dating_state TEXT NOT NULL CHECK (dating_state IN ('wake_day','timezone_unknown')),
      timezone TEXT CHECK (timezone IS NULL OR length(timezone) BETWEEN 1 AND 80),
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      started_at_us INTEGER NOT NULL,
      ended_at_us INTEGER NOT NULL,
      container_state TEXT NOT NULL
        CHECK (container_state IN ('anchored','anchor_overlap','stages_only')),
      stage_state TEXT NOT NULL CHECK (stage_state IN ('disjoint','overlapping','none')),
      coverage_state TEXT NOT NULL
        CHECK (coverage_state IN ('anchored_full','anchored_partial','stages_only','unknown')),
      completeness TEXT NOT NULL
        CHECK (completeness IN ('complete','partial','unknown','stale')),
      resolution_state TEXT NOT NULL
        CHECK (resolution_state IN ('resolved','lineage_conflict')),
      in_bed_duration_s INTEGER CHECK (in_bed_duration_s IS NULL OR in_bed_duration_s >= 0),
      asleep_duration_s INTEGER CHECK (asleep_duration_s IS NULL OR asleep_duration_s >= 0),
      awake_duration_s INTEGER CHECK (awake_duration_s IS NULL OR awake_duration_s >= 0),
      segment_count INTEGER NOT NULL CHECK (segment_count >= 0),
      unmapped_segment_count INTEGER NOT NULL CHECK (unmapped_segment_count >= 0),
      overlap_conflict_count INTEGER NOT NULL CHECK (overlap_conflict_count >= 0),
      gap_count INTEGER NOT NULL CHECK (gap_count >= 0),
      lineage_group TEXT CHECK (lineage_group IS NULL OR length(lineage_group) = 64),
      lineage_conflict_group_count INTEGER NOT NULL
        CHECK (lineage_conflict_group_count >= 0),
      input_count INTEGER NOT NULL CHECK (input_count > 0),
      projector_version INTEGER NOT NULL CHECK (projector_version > 0),
      input_hash TEXT NOT NULL CHECK (length(input_hash) = 64),
      computed_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_instance_id, producer, device_id, session_key, projector_version),
      CHECK (ended_at_us >= started_at_us),
      CHECK (dating_state != 'wake_day' OR (sleep_day IS NOT NULL AND timezone IS NOT NULL)),
      CHECK (dating_state != 'timezone_unknown' OR sleep_day IS NULL)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_apple_sleep_session_segments (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      session_id INTEGER NOT NULL
        REFERENCES health_apple_sleep_sessions(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL CHECK (ordinal >= 0),
      segment_key TEXT NOT NULL CHECK (length(segment_key) BETWEEN 1 AND 256),
      canonical_label TEXT NOT NULL CHECK (length(canonical_label) BETWEEN 1 AND 80),
      provider_label TEXT CHECK (provider_label IS NULL OR length(provider_label) <= 256),
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      started_at_us INTEGER NOT NULL,
      ended_at_us INTEGER NOT NULL,
      contained INTEGER NOT NULL CHECK (contained IN (0, 1)),
      UNIQUE (session_id, segment_key),
      CHECK (ended_at_us >= started_at_us)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_apple_sleep_session_inputs (
      session_id INTEGER NOT NULL
        REFERENCES health_apple_sleep_sessions(id) ON DELETE CASCADE,
      source_object_id INTEGER NOT NULL
        REFERENCES health_source_objects(id) ON DELETE RESTRICT,
      PRIMARY KEY (session_id, source_object_id)
    )
    """)

    for statement <- [
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_sessions_window ON health_apple_sleep_sessions(window_date, started_at_us, id)",
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_sessions_group ON health_apple_sleep_sessions(source_instance_id, producer, device_id, window_date)",
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_sessions_lineage ON health_apple_sleep_sessions(lineage_group) WHERE lineage_group IS NOT NULL",
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_session_inputs_object ON health_apple_sleep_session_inputs(source_object_id)"
        ] do
      execute(statement)
    end
  end

  # Health evidence is forward-only. A code rollback must not delete retained
  # derived state that a later deploy would otherwise reuse.
  def down, do: :ok
end
