defmodule Mcp.Repos.Environment.Migrations.AddLocationNormalizations do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS location_normalizations (
      source_hash TEXT PRIMARY KEY NOT NULL CHECK (length(source_hash) = 64),
      city TEXT NOT NULL CHECK (length(city) BETWEEN 1 AND 100),
      country_code TEXT NOT NULL CHECK (length(country_code) = 2),
      confidence TEXT NOT NULL CHECK (confidence = 'high'),
      model TEXT CHECK (model IS NULL OR length(model) <= 200),
      created_at INTEGER NOT NULL CHECK (created_at >= 0),
      updated_at INTEGER NOT NULL CHECK (updated_at >= 0)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS location_normalizations_city_country_index
    ON location_normalizations(city, country_code)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS location_normalizations")
  end
end
