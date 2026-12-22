defmodule Mcp.Health.SyncCursor do
  @moduledoc false

  alias Mcp.Repos.Health, as: Repo

  def get(connector, connection_id, resource_kind)
      when is_binary(connector) and is_binary(connection_id) and is_binary(resource_kind) do
    case Repo.query!(
           """
           SELECT cursor_value
           FROM health_sync_cursors
           WHERE connector = ? AND connection_id = ? AND resource_kind = ?
           """,
           [connector, connection_id, resource_kind]
         ).rows do
      [[cursor]] when is_integer(cursor) -> cursor
      [] -> nil
    end
  end

  def advance(connector, connection_id, resource_kind, cursor)
      when is_binary(connector) and is_binary(connection_id) and is_binary(resource_kind) and
             is_integer(cursor) and cursor >= 0 do
    Repo.query!(
      """
      INSERT INTO health_sync_cursors (
        connector, connection_id, resource_kind, cursor_value
      ) VALUES (?, ?, ?, ?)
      ON CONFLICT(connector, connection_id, resource_kind) DO UPDATE SET
        cursor_value = excluded.cursor_value,
        updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
      WHERE excluded.cursor_value > health_sync_cursors.cursor_value
      """,
      [connector, connection_id, resource_kind, cursor]
    )

    :ok
  end
end
