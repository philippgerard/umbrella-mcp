defmodule Mcp.Repos.Insights.Migrations.CreateInsightsPatterns do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS pattern_runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      scan_started_at INTEGER NOT NULL,
      scan_completed_at INTEGER NOT NULL,
      status TEXT NOT NULL CHECK (status IN ('completed', 'partial', 'failed')),
      window_from TEXT,
      window_to TEXT,
      algorithm_version TEXT NOT NULL,
      candidate_count INTEGER NOT NULL DEFAULT 0 CHECK (candidate_count >= 0),
      metadata TEXT NOT NULL DEFAULT '{}',
      inserted_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS pattern_runs_completed_at_index
    ON pattern_runs(scan_completed_at DESC, id DESC)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS pattern_candidates (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      fingerprint TEXT NOT NULL,
      first_run_id INTEGER NOT NULL REFERENCES pattern_runs(id) ON DELETE RESTRICT,
      last_run_id INTEGER NOT NULL REFERENCES pattern_runs(id) ON DELETE RESTRICT,
      pattern_type TEXT NOT NULL,
      factor_key TEXT NOT NULL,
      outcome_key TEXT NOT NULL,
      lag_days INTEGER NOT NULL DEFAULT 0,
      source_key TEXT,
      window_from TEXT,
      window_to TEXT,
      evidence_state TEXT NOT NULL CHECK (evidence_state IN ('tentative', 'recurring', 'robust', 'weakened')),
      owner_preference TEXT NOT NULL DEFAULT 'new' CHECK (owner_preference IN ('new', 'following', 'dismissed')),
      first_seen INTEGER NOT NULL,
      last_seen INTEGER NOT NULL,
      last_changed INTEGER NOT NULL,
      last_notified INTEGER,
      current_evidence TEXT NOT NULL DEFAULT '{}',
      current_summary TEXT NOT NULL DEFAULT '{}',
      prior_summary TEXT,
      history TEXT NOT NULL DEFAULT '[]',
      inserted_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      UNIQUE (fingerprint)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS pattern_candidates_state_index
    ON pattern_candidates(evidence_state, owner_preference, last_seen DESC)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS pattern_candidates_last_seen_index
    ON pattern_candidates(last_seen DESC, id DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS pattern_candidates")
    execute("DROP TABLE IF EXISTS pattern_runs")
  end
end
