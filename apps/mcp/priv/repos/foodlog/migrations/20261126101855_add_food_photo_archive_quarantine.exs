defmodule Mcp.Repos.Food.Migrations.AddFoodPhotoArchiveQuarantine do
  use Ecto.Migration

  def up do
    execute(fn ->
      %{rows: columns} = repo().query!("PRAGMA table_info(food_entries)", [], log: false)

      unless Enum.any?(columns, fn [_cid, name | _] -> name == "image_archive_quarantined_at" end) do
        repo().query!(
          "ALTER TABLE food_entries ADD COLUMN image_archive_quarantined_at INTEGER",
          [],
          log: false
        )
      end
    end)
  end

  # Preserve quarantine state if an older release is restored.
  def down, do: :ok
end
