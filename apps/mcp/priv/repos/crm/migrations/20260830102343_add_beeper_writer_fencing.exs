defmodule Mcp.Repos.Crm.Migrations.AddBeeperWriterFencing do
  use Ecto.Migration

  def up do
    execute(fn ->
      add_column_if_missing(
        "crm_chat_ingest_batches",
        "writer_epoch",
        "INTEGER NOT NULL DEFAULT 0 CHECK (writer_epoch >= 0)"
      )

      add_column_if_missing(
        "crm_chat_activity_days",
        "writer_epoch",
        "INTEGER NOT NULL DEFAULT 0 CHECK (writer_epoch >= 0)"
      )

      repo().query!(
        """
        CREATE TABLE IF NOT EXISTS crm_chat_writer_lease (
          singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
          owner_installation_hash TEXT NOT NULL,
          writer_epoch INTEGER NOT NULL,
          grant_hash TEXT NOT NULL,
          lease_expires_at INTEGER NOT NULL,
          released_at INTEGER,
          revision INTEGER NOT NULL DEFAULT 1,
          acquired_at INTEGER NOT NULL,
          renewed_at INTEGER NOT NULL,
          created_at TEXT NOT NULL DEFAULT (datetime('now')),
          updated_at TEXT NOT NULL DEFAULT (datetime('now')),
          CHECK (writer_epoch >= 1),
          CHECK (lease_expires_at >= 0),
          CHECK (released_at IS NULL OR released_at >= 0),
          CHECK (revision >= 1),
          CHECK (acquired_at >= 0),
          CHECK (renewed_at >= acquired_at)
        )
        """,
        [],
        log: false
      )
    end)
  end

  def down do
    execute(fn ->
      repo().query!("DROP TABLE IF EXISTS crm_chat_writer_lease", [], log: false)

      drop_column_if_present("crm_chat_activity_days", "writer_epoch")
      drop_column_if_present("crm_chat_ingest_batches", "writer_epoch")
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
