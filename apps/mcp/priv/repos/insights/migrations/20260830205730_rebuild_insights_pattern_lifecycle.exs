defmodule Mcp.Repos.Insights.Migrations.RebuildInsightsPatternLifecycle do
  use Ecto.Migration

  @run_columns [
    {"scan_request_id", "INTEGER REFERENCES pattern_scan_requests(id) ON DELETE SET NULL"},
    {"scan_kind", "TEXT NOT NULL DEFAULT 'legacy'"},
    {"authoritative", "INTEGER NOT NULL DEFAULT 0 CHECK (authoritative IN (0, 1))"},
    {"evidence_model_version", "INTEGER NOT NULL DEFAULT 1 CHECK (evidence_model_version >= 1)"},
    {"feature_version", "INTEGER"},
    {"readiness", "TEXT NOT NULL DEFAULT '{}'"},
    {"rejection_funnel", "TEXT NOT NULL DEFAULT '{}'"},
    {"feature_coverage", "TEXT NOT NULL DEFAULT '{}'"},
    {"warnings", "TEXT NOT NULL DEFAULT '[]'"},
    {"duration_ms", "INTEGER CHECK (duration_ms IS NULL OR duration_ms >= 0)"}
  ]

  @candidate_columns [
    {"semantic_fingerprint", "TEXT"},
    {"canonical_run_id", "INTEGER REFERENCES pattern_runs(id) ON DELETE SET NULL"},
    {"canonical_evidence_id", "INTEGER"},
    {"latest_evidence_id", "INTEGER"},
    {"evidence_model_version", "INTEGER NOT NULL DEFAULT 1 CHECK (evidence_model_version >= 1)"},
    {"readiness", "TEXT NOT NULL DEFAULT '{}'"},
    {"last_checked", "INTEGER"},
    {"confirmation_count", "INTEGER NOT NULL DEFAULT 0 CHECK (confirmation_count >= 0)"},
    {"confirmed_through", "TEXT"},
    {"comparable_miss_count", "INTEGER NOT NULL DEFAULT 0 CHECK (comparable_miss_count >= 0)"},
    {"last_comparable_miss_at", "INTEGER"},
    {"last_comparable_miss_through", "TEXT"},
    {"pending_direction", "TEXT"},
    {"contradiction_count", "INTEGER NOT NULL DEFAULT 0 CHECK (contradiction_count >= 0)"},
    {"last_contradiction_at", "INTEGER"},
    {"last_contradiction_through", "TEXT"}
  ]

  def up do
    execute(fn ->
      repo().query!(
        """
        CREATE TABLE IF NOT EXISTS pattern_scan_requests (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          public_id TEXT NOT NULL UNIQUE,
          request_key TEXT UNIQUE,
          scan_kind TEXT NOT NULL CHECK (scan_kind IN ('canonical', 'diagnostic')),
          origin TEXT NOT NULL CHECK (origin IN ('scheduled', 'console', 'mcp', 'legacy')),
          params TEXT NOT NULL DEFAULT '{}',
          state TEXT NOT NULL CHECK (state IN ('queued', 'running', 'retrying', 'completed', 'partial', 'failed')),
          attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
          oban_job_id INTEGER,
          terminal_run_id INTEGER REFERENCES pattern_runs(id) ON DELETE SET NULL,
          requested_at INTEGER NOT NULL,
          started_at INTEGER,
          finished_at INTEGER,
          error_code TEXT,
          error_summary TEXT,
          inserted_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        )
        """,
        [],
        log: false
      )

      repo().query!(
        """
        CREATE UNIQUE INDEX IF NOT EXISTS pattern_scan_requests_active_canonical_index
        ON pattern_scan_requests(scan_kind)
        WHERE scan_kind = 'canonical' AND state IN ('queued', 'running', 'retrying')
        """,
        [],
        log: false
      )

      repo().query!(
        """
        CREATE INDEX IF NOT EXISTS pattern_scan_requests_requested_at_index
        ON pattern_scan_requests(requested_at DESC, id DESC)
        """,
        [],
        log: false
      )

      Enum.each(@run_columns, fn {column, definition} ->
        add_column_if_missing("pattern_runs", column, definition)
      end)

      repo().query!(
        """
        CREATE TABLE IF NOT EXISTS pattern_run_sources (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          run_id INTEGER NOT NULL REFERENCES pattern_runs(id) ON DELETE CASCADE,
          source_name TEXT NOT NULL,
          state TEXT NOT NULL CHECK (state IN ('ready', 'no_history', 'skipped', 'truncated', 'failed', 'unknown')),
          reason_code TEXT,
          observed_days INTEGER NOT NULL DEFAULT 0 CHECK (observed_days >= 0),
          expected_days INTEGER NOT NULL DEFAULT 0 CHECK (expected_days >= 0),
          coverage REAL,
          first_observed_on TEXT,
          last_observed_on TEXT,
          details TEXT NOT NULL DEFAULT '{}',
          inserted_at INTEGER NOT NULL,
          UNIQUE (run_id, source_name)
        )
        """,
        [],
        log: false
      )

      repo().query!(
        """
        CREATE INDEX IF NOT EXISTS pattern_run_sources_state_index
        ON pattern_run_sources(run_id, state, source_name)
        """,
        [],
        log: false
      )

      Enum.each(@candidate_columns, fn {column, definition} ->
        add_column_if_missing("pattern_candidates", column, definition)
      end)

      repo().query!(
        """
        CREATE INDEX IF NOT EXISTS pattern_candidates_semantic_index
        ON pattern_candidates(semantic_fingerprint, last_seen DESC, id DESC)
        """,
        [],
        log: false
      )

      repo().query!(
        """
        CREATE TABLE IF NOT EXISTS pattern_evidence (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          run_id INTEGER NOT NULL REFERENCES pattern_runs(id) ON DELETE CASCADE,
          candidate_id INTEGER REFERENCES pattern_candidates(id) ON DELETE SET NULL,
          fingerprint TEXT NOT NULL,
          semantic_fingerprint TEXT NOT NULL,
          pattern_type TEXT NOT NULL,
          factor_key TEXT NOT NULL,
          outcome_key TEXT NOT NULL,
          lag_days INTEGER NOT NULL DEFAULT 0,
          source_key TEXT,
          scan_kind TEXT NOT NULL CHECK (scan_kind IN ('canonical', 'diagnostic', 'legacy')),
          evidence_model_version INTEGER NOT NULL DEFAULT 1 CHECK (evidence_model_version >= 1),
          evidence_state TEXT NOT NULL CHECK (evidence_state IN ('tentative', 'recurring', 'robust', 'weakened')),
          decision TEXT NOT NULL DEFAULT 'hit' CHECK (decision IN ('hit', 'comparable_miss', 'contradiction', 'not_evaluable')),
          candidate_authoritative INTEGER NOT NULL DEFAULT 0 CHECK (candidate_authoritative IN (0, 1)),
          readiness TEXT NOT NULL DEFAULT '{}',
          evidence TEXT NOT NULL DEFAULT '{}',
          summary TEXT NOT NULL DEFAULT '{}',
          observed_at INTEGER NOT NULL,
          inserted_at INTEGER NOT NULL,
          UNIQUE (run_id, semantic_fingerprint, decision)
        )
        """,
        [],
        log: false
      )

      repo().query!(
        """
        CREATE INDEX IF NOT EXISTS pattern_evidence_candidate_index
        ON pattern_evidence(candidate_id, observed_at DESC, id DESC)
        """,
        [],
        log: false
      )

      repo().query!(
        """
        UPDATE pattern_candidates
        SET semantic_fingerprint = COALESCE(semantic_fingerprint, fingerprint),
            canonical_run_id = COALESCE(canonical_run_id, last_run_id),
            evidence_model_version = COALESCE(evidence_model_version, 1),
            last_checked = COALESCE(last_checked, last_seen)
        """,
        [],
        log: false
      )
    end)
  end

  def down do
    execute(fn ->
      repo().query!("DROP TABLE IF EXISTS pattern_evidence", [], log: false)
      repo().query!("DROP TABLE IF EXISTS pattern_run_sources", [], log: false)
      repo().query!("DROP INDEX IF EXISTS pattern_candidates_semantic_index", [], log: false)

      Enum.each(Enum.reverse(@candidate_columns), fn {column, _definition} ->
        drop_column_if_present("pattern_candidates", column)
      end)

      Enum.each(Enum.reverse(@run_columns), fn {column, _definition} ->
        drop_column_if_present("pattern_runs", column)
      end)

      repo().query!("DROP TABLE IF EXISTS pattern_scan_requests", [], log: false)
    end)
  end

  defp add_column_if_missing(table, column, definition) do
    unless column?(table, column) do
      repo().query!("ALTER TABLE #{table} ADD COLUMN #{column} #{definition}", [], log: false)
    end
  end

  defp drop_column_if_present(table, column) do
    if column?(table, column) do
      repo().query!("ALTER TABLE #{table} DROP COLUMN #{column}", [], log: false)
    end
  end

  defp column?(table, name) do
    %{rows: rows} = repo().query!("PRAGMA table_info(#{table})", [], log: false)
    Enum.any?(rows, fn [_cid, column | _rest] -> column == name end)
  end
end
