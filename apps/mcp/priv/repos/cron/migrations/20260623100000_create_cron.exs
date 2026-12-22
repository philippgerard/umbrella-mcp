defmodule Mcp.Repos.Cron.Migrations.CreateCron do
  use Ecto.Migration

  # Byte-for-byte the predecessor cron schema (jobs + runs), IF NOT EXISTS so the
  # live SQLite file can be adopted in place (§6 data-continuity). The polling
  # scheduler is replaced by Oban in the umbrella, but the registry schema is
  # preserved: agents register jobs; the operator owns the action allowlist.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS jobs (
      id            INTEGER PRIMARY KEY AUTOINCREMENT,
      agent         TEXT NOT NULL,
      name          TEXT NOT NULL,
      action        TEXT NOT NULL,
      payload       TEXT,
      schedule_kind TEXT NOT NULL CHECK (schedule_kind IN ('cron','once')),
      cron_expr     TEXT,
      run_at        TEXT,
      timezone      TEXT NOT NULL DEFAULT 'UTC',
      enabled       INTEGER NOT NULL DEFAULT 1,
      created_at    TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at    TEXT NOT NULL DEFAULT (datetime('now')),
      last_run_at   TEXT,
      last_status   TEXT,
      last_detail   TEXT,
      next_run_at   TEXT,
      run_count     INTEGER NOT NULL DEFAULT 0,
      UNIQUE(agent, name)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_jobs_enabled_next ON jobs(enabled, next_run_at)")
    execute("CREATE INDEX IF NOT EXISTS idx_jobs_agent ON jobs(agent)")

    execute("""
    CREATE TABLE IF NOT EXISTS runs (
      id          INTEGER PRIMARY KEY AUTOINCREMENT,
      job_id      INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
      fired_at    TEXT NOT NULL DEFAULT (datetime('now')),
      status      TEXT NOT NULL,
      detail      TEXT,
      duration_ms INTEGER
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_runs_job ON runs(job_id, fired_at DESC)")
  end

  def down do
    execute("DROP TABLE IF EXISTS runs")
    execute("DROP TABLE IF EXISTS jobs")
  end
end
