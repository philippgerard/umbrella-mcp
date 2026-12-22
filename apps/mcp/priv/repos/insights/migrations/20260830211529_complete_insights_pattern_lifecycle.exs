defmodule Mcp.Repos.Insights.Migrations.CompleteInsightsPatternLifecycle do
  use Ecto.Migration

  def up do
    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS pattern_runs_scan_request_index
    ON pattern_runs(scan_request_id) WHERE scan_request_id IS NOT NULL
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS pattern_runs_scan_request_index")
  end
end
