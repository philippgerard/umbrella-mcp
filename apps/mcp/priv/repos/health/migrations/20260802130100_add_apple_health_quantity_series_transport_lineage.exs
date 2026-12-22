defmodule Mcp.Repos.Health.Migrations.AddAppleHealthQuantitySeriesTransportLineage do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS health_apple_quantity_series_chunk_transports (
      series_id INTEGER NOT NULL,
      chunk_index INTEGER NOT NULL,
      transport_ref TEXT NOT NULL CHECK (length(transport_ref) BETWEEN 1 AND 128),
      first_seen_at INTEGER NOT NULL,
      last_seen_at INTEGER NOT NULL,
      PRIMARY KEY (series_id, chunk_index, transport_ref),
      FOREIGN KEY (series_id, chunk_index)
        REFERENCES health_apple_quantity_series_chunks(series_id, chunk_index)
        ON DELETE RESTRICT
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS health_apple_quantity_series_transport_prefix_idx
    ON health_apple_quantity_series_chunk_transports (series_id, transport_ref, chunk_index)
    """)
  end

  def down, do: :ok
end
