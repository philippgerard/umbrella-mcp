defmodule Mcp.Repos.Health.Migrations.AddBloodPanelSampledAtInstantIndex do
  use Ecto.Migration

  def up do
    execute("""
    CREATE INDEX IF NOT EXISTS idx_blood_panels_sampled_at_instant
    ON blood_panels(julianday(sampled_at))
    """)
  end

  def down,
    do: execute("DROP INDEX IF EXISTS idx_blood_panels_sampled_at_instant")
end
