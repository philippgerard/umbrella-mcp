defmodule Mcp.Repos.Food.Migrations.AddStatedNutrientProvenance do
  use Ecto.Migration

  # SQLite has no ADD COLUMN IF NOT EXISTS. Inspect adopted databases so this
  # additive migration is safe for both the cumulative fresh schema and live
  # stores that may already contain an intermediate column.
  def up do
    execute(fn ->
      item_columns = table_columns("food_items")

      add_column_unless_present(
        item_columns,
        "water_per_100g",
        "ALTER TABLE food_items ADD COLUMN water_per_100g REAL"
      )

      add_column_unless_present(
        item_columns,
        "stated_nutrient_provenance",
        """
        ALTER TABLE food_items
        ADD COLUMN stated_nutrient_provenance TEXT
          CHECK (
            stated_nutrient_provenance IS NULL OR
            length(stated_nutrient_provenance) BETWEEN 2 AND 4096
          )
        """
      )

      add_column_unless_present(
        table_columns("food_memory"),
        "water_per_100g",
        "ALTER TABLE food_memory ADD COLUMN water_per_100g REAL"
      )
    end)
  end

  # Forward-only compatibility migration: rebuilding food_items merely to drop
  # nullable columns would put adopted owner data at unnecessary risk.
  def down, do: :ok

  defp add_column_unless_present(columns, name, sql) do
    unless MapSet.member?(columns, name) do
      repo().query!(sql, [], log: false)
    end
  end

  defp table_columns(table) do
    %{rows: rows} = repo().query!("PRAGMA table_info(#{table})", [], log: false)
    MapSet.new(rows, fn [_cid, name | _rest] -> name end)
  end
end
