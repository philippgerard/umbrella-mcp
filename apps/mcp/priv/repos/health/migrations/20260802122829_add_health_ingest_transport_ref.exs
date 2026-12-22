defmodule Mcp.Repos.Health.Migrations.AddHealthIngestTransportRef do
  use Ecto.Migration

  def up do
    execute(fn ->
      %{rows: rows} = repo().query!("PRAGMA table_info(health_ingest_batches)", [], log: false)
      columns = MapSet.new(rows, fn [_cid, name | _rest] -> name end)

      unless MapSet.member?(columns, "transport_ref") do
        repo().query!(
          """
          ALTER TABLE health_ingest_batches
          ADD COLUMN transport_ref TEXT
            CHECK (transport_ref IS NULL OR length(transport_ref) BETWEEN 1 AND 128)
          """,
          [],
          log: false
        )
      end
    end)
  end

  # Forward-only transport lineage: a rollback must not erase which installation
  # delivered an accepted Health batch.
  def down, do: :ok
end
