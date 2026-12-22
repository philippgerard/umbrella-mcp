defmodule Mcp.Repos.Insights.Migrations.CreateInsightsPatternLedgerRevision do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS pattern_ledger_state (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      revision INTEGER NOT NULL DEFAULT 0 CHECK (revision >= 0)
    )
    """)

    execute("INSERT OR IGNORE INTO pattern_ledger_state (id, revision) VALUES (1, 0)")

    for {name, event} <- [{"insert", "INSERT"}, {"update", "UPDATE"}, {"delete", "DELETE"}] do
      execute("""
      CREATE TRIGGER IF NOT EXISTS pattern_candidates_revision_#{name}
      AFTER #{event} ON pattern_candidates
      BEGIN
        UPDATE pattern_ledger_state SET revision = revision + 1 WHERE id = 1;
      END
      """)
    end
  end

  def down do
    execute("DROP TRIGGER IF EXISTS pattern_candidates_revision_insert")
    execute("DROP TRIGGER IF EXISTS pattern_candidates_revision_update")
    execute("DROP TRIGGER IF EXISTS pattern_candidates_revision_delete")
    execute("DROP TABLE IF EXISTS pattern_ledger_state")
  end
end
