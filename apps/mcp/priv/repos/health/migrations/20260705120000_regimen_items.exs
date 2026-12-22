defmodule Mcp.Repos.Health.Migrations.RegimenItems do
  use Ecto.Migration

  # Current medication/supplement regimen as atomic rows (not zettel docs).
  # One table, discriminated by kind; a row is "active" while ended_on IS NULL.
  # IF NOT EXISTS + additive, per the adoption rule.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS regimen_items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL CHECK (kind IN ('medication','supplement')),
      name TEXT NOT NULL,
      dose REAL,
      dose_unit TEXT,
      form TEXT,
      schedule TEXT,
      reason TEXT,
      started_on TEXT,
      ended_on TEXT,
      notes TEXT,
      created_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000),
      updated_at INTEGER NOT NULL DEFAULT (unixepoch() * 1000)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_regimen_items_kind ON regimen_items(kind, ended_on)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS regimen_items")
  end
end
