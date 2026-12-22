defmodule Mcp.Repos.Health.Migrations.AddSymptomNormalizationTerms do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS symptom_normalization_terms (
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
      "CREATE INDEX IF NOT EXISTS idx_symptom_normalization_terms_status ON symptom_normalization_terms(status)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS idx_symptom_normalization_terms_canonical ON symptom_normalization_terms(canonical)"
    )

    alter table(:symptom_observations) do
      add :normalization_reason, :text
      add :normalization_catalog_revision, :text
      add :normalization_attempted_at, :integer
      add :normalization_retry_after, :integer
    end
  end

  def down do
    alter table(:symptom_observations) do
      remove :normalization_reason
      remove :normalization_catalog_revision
      remove :normalization_attempted_at
      remove :normalization_retry_after
    end

    execute("DROP TABLE IF EXISTS symptom_normalization_terms")
  end
end
