defmodule Mcp.Repos.Health.Migrations.CreateHealth do
  use Ecto.Migration

  # The 6 core concept tables in their FINAL state (post predecessor migration
  # 0007). IF NOT EXISTS so the live health.db is adoptable in place. The
  # whoop/withings token + sync_state tables are intentionally omitted (adapters
  # deferred); they remain untouched if present in an adopted file.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS activity_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      local_date TEXT NOT NULL,
      activity_kind TEXT NOT NULL CHECK (activity_kind IN (
        'strength','cardio_steady','cardio_intense','hiit','mobility','walking','other'
      )),
      active_kcal REAL,
      intensity REAL,
      raw_payload TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (source, source_event_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_activity_events_local_date ON activity_events(local_date)")
    execute("CREATE INDEX IF NOT EXISTS idx_activity_events_kind ON activity_events(activity_kind)")

    execute("""
    CREATE TABLE IF NOT EXISTS biometric_daily (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      local_date TEXT NOT NULL,
      recovery_score INTEGER,
      hrv_rmssd_ms REAL,
      rhr_bpm REAL,
      sleep_minutes INTEGER,
      sleep_efficiency REAL,
      strain REAL,
      raw_payload TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      total_kcal_24h REAL,
      UNIQUE (source, source_event_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_biometric_daily_local_date ON biometric_daily(local_date)")

    execute("""
    CREATE TABLE IF NOT EXISTS body_composition (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      measured_at TEXT NOT NULL,
      local_date TEXT NOT NULL,
      weight_kg REAL,
      body_fat_pct REAL,
      fat_free_mass_kg REAL,
      fat_mass_kg REAL,
      muscle_mass_kg REAL,
      bone_mass_kg REAL,
      hydration_kg REAL,
      raw_payload TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (source, source_event_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_body_composition_local_date ON body_composition(local_date)")
    execute("CREATE INDEX IF NOT EXISTS idx_body_composition_measured_at ON body_composition(measured_at)")

    execute("""
    CREATE TABLE IF NOT EXISTS blood_panels (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      sampled_at TEXT,
      lab TEXT,
      panel_name TEXT,
      notes TEXT,
      raw_payload TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (source, source_event_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_blood_panels_sampled_at ON blood_panels(sampled_at)")

    execute("""
    CREATE TABLE IF NOT EXISTS blood_markers (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      panel_id INTEGER NOT NULL REFERENCES blood_panels(id) ON DELETE CASCADE,
      marker TEXT NOT NULL,
      value REAL,
      value_text TEXT,
      comparator TEXT,
      unit TEXT,
      reference_low REAL,
      reference_high REAL,
      optimal_low REAL,
      optimal_high REAL,
      flag TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      CHECK (value IS NOT NULL OR value_text IS NOT NULL),
      CHECK (comparator IS NULL OR comparator IN ('<','<=','>','>='))
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_blood_markers_marker ON blood_markers(marker)")
    execute("CREATE INDEX IF NOT EXISTS idx_blood_markers_panel_id ON blood_markers(panel_id)")

    execute("""
    CREATE TABLE IF NOT EXISTS vital_measurements (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      measured_at TEXT NOT NULL,
      local_date TEXT NOT NULL,
      kind TEXT NOT NULL CHECK (kind IN (
        'blood_pressure','body_temperature','skin_temperature','spo2',
        'heart_rate_spot','glucose','other'
      )),
      systolic_mmhg REAL,
      diastolic_mmhg REAL,
      pulse_rate_bpm REAL,
      temperature_c REAL,
      spo2_pct REAL,
      heart_rate_bpm REAL,
      glucose_mg_dl REAL,
      value REAL,
      unit TEXT,
      notes TEXT,
      raw_payload TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (source, source_event_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_vital_measurements_local_date ON vital_measurements(local_date)")
    execute("CREATE INDEX IF NOT EXISTS idx_vital_measurements_kind ON vital_measurements(kind)")
    execute("CREATE INDEX IF NOT EXISTS idx_vital_measurements_measured_at ON vital_measurements(measured_at)")
  end

  def down do
    for t <- ~w(vital_measurements blood_markers blood_panels body_composition biometric_daily activity_events) do
      execute("DROP TABLE IF EXISTS #{t}")
    end
  end
end
