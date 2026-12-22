defmodule Mcp.Repos.Health.Migrations.AddSymptomObservations do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS symptom_observations (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      recorded_by TEXT NOT NULL,
      connection_id TEXT,
      observed_at TEXT NOT NULL,
      local_date TEXT NOT NULL,
      evidence_kind TEXT NOT NULL CHECK (evidence_kind IN ('reported','observed')),
      basis TEXT NOT NULL,
      review_status TEXT NOT NULL CHECK (review_status IN ('confirmed','unconfirmed','rejected')),
      symptom TEXT NOT NULL,
      symptom_key TEXT NOT NULL,
      state TEXT NOT NULL DEFAULT 'present' CHECK (state IN ('present','resolved')),
      severity REAL CHECK (severity IS NULL OR (severity >= 0 AND severity <= 10)),
      body_area TEXT,
      notes TEXT,
      confidence REAL CHECK (confidence IS NULL OR (confidence >= 0 AND confidence <= 1)),
      reviewed_by TEXT,
      reviewed_at TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      UNIQUE (source, source_event_id),
      CHECK (
        (evidence_kind = 'reported' AND confidence IS NULL) OR
        (evidence_kind = 'observed' AND confidence IS NOT NULL)
      )
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_symptom_observations_local_date ON symptom_observations(local_date)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS idx_symptom_observations_key_date ON symptom_observations(symptom_key, local_date)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS idx_symptom_observations_review ON symptom_observations(review_status, local_date)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS symptom_observations")
  end
end
