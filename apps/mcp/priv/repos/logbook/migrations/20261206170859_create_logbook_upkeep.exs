defmodule Mcp.Repos.Logbook.Migrations.CreateLogbookUpkeep do
  use Ecto.Migration

  # Additive bookkeeping for memory upkeep. Neither table alters `log_entries`,
  # its FTS table, its triggers, or the link and provenance tables, so the live
  # database keeps working across deploys.
  #
  # `log_entry_reviews` records that an entry was examined for one kind of
  # upkeep work and needs nothing further. A row only removes the entry from
  # future worklists; it never hides, edits or deletes the entry.
  #
  # `logbook_upkeep_runs` records that an upkeep run reported back, and how far
  # the agent's current-state document reflects the journal.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS log_entry_reviews (
      entry_id INTEGER NOT NULL,
      kind TEXT NOT NULL CHECK (kind IN ('correction','open_question')),
      recorded_by TEXT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now')),
      PRIMARY KEY (entry_id, kind)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS logbook_upkeep_runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      agent TEXT NOT NULL,
      covered_through_entry_id INTEGER NULL,
      reviewed_count INTEGER NOT NULL DEFAULT 0,
      note TEXT NULL,
      recorded_by TEXT NULL,
      created_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_logbook_upkeep_runs_agent ON logbook_upkeep_runs(agent, id)"
    )
  end

  def down do
    execute("DROP INDEX IF EXISTS idx_logbook_upkeep_runs_agent")
    execute("DROP TABLE IF EXISTS logbook_upkeep_runs")
    execute("DROP TABLE IF EXISTS log_entry_reviews")
  end
end
