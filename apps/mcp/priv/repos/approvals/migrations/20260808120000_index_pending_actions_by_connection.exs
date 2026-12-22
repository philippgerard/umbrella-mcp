defmodule Mcp.Repos.Approvals.Migrations.IndexPendingActionsByConnection do
  use Ecto.Migration

  # Additive index for the agent-facing recovery listing
  # (`Mcp.Approvals.list_for_connection/4`), which filters on
  # `origin_connection_id` and orders by `requested_at`. The only pre-existing
  # secondary index is on (status, expires_at), so without this every call full
  # scans and sorts `pending_actions` — an append-only table whose terminal rows
  # are never pruned — even though ~20 rows are returned. `tool` is deliberately
  # NOT in the key: keeping `requested_at` adjacent to the connection lets SQLite
  # satisfy the ORDER BY from the index and filter `tool` as a residual.
  # IF NOT EXISTS so a redeploy never fights an existing volume.
  def up do
    execute("""
    CREATE INDEX IF NOT EXISTS idx_pending_conn_requested
      ON pending_actions(origin_connection_id, requested_at)
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS idx_pending_conn_requested")
  end
end
