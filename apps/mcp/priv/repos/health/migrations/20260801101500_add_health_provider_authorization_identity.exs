defmodule Mcp.Repos.Health.Migrations.AddHealthProviderAuthorizationIdentity do
  use Ecto.Migration

  # SQLite has no portable ADD COLUMN IF NOT EXISTS. Production may already have
  # applied an intermediate version of this additive migration, so inspect the
  # adopted table before changing it.
  def up do
    execute(fn ->
      %{rows: rows} =
        repo().query!("PRAGMA table_info(provider_authorization_state)", [], log: false)

      columns = MapSet.new(rows, fn [_cid, name | _rest] -> name end)

      unless MapSet.member?(columns, "connection_id") do
        repo().query!(
          """
          ALTER TABLE provider_authorization_state
          ADD COLUMN connection_id TEXT
            CHECK (connection_id IS NULL OR length(connection_id) BETWEEN 1 AND 256)
          """,
          [],
          log: false
        )
      end
    end)
  end

  # Forward-only account lineage: a code rollback must not erase the durable
  # binding used to keep provider accounts separate.
  def down, do: :ok
end
