defmodule Mcp.Repos.Mood.Migrations.CreateMoodObservations do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS mood_observations (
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
      valence REAL CHECK (valence IS NULL OR (valence >= 1 AND valence <= 9)),
      arousal REAL CHECK (arousal IS NULL OR (arousal >= 1 AND arousal <= 9)),
      stress REAL CHECK (stress IS NULL OR (stress >= 0 AND stress <= 10)),
      energy REAL CHECK (energy IS NULL OR (energy >= 0 AND energy <= 10)),
      labels_json TEXT NOT NULL DEFAULT '[]',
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
      ),
      CHECK (
        valence IS NOT NULL OR arousal IS NOT NULL OR stress IS NOT NULL OR
        energy IS NOT NULL OR labels_json <> '[]'
      )
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_mood_observations_local_date ON mood_observations(local_date)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS idx_mood_observations_review ON mood_observations(review_status, local_date)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS mood_observations")
  end
end
