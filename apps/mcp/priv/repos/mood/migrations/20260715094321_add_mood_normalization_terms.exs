defmodule Mcp.Repos.Mood.Migrations.AddMoodNormalizationTerms do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS mood_normalization_terms (
      raw_key TEXT PRIMARY KEY NOT NULL,
      raw_example TEXT NOT NULL,
      canonical TEXT,
      status TEXT NOT NULL CHECK (status IN ('accepted','proposed','unmapped')),
      suggestion TEXT,
      method TEXT NOT NULL,
      confidence TEXT CHECK (confidence IS NULL OR confidence IN ('low','medium','high')),
      model TEXT,
      reason TEXT,
      normalizer_version INTEGER NOT NULL,
      catalog_revision TEXT NOT NULL,
      attempted_at INTEGER,
      retry_after INTEGER,
      updated_by TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_mood_normalization_terms_status ON mood_normalization_terms(status)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS idx_mood_normalization_terms_canonical ON mood_normalization_terms(canonical)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS mood_normalization_terms")
  end
end
