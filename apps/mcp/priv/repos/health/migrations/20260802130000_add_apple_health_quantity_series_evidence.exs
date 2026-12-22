defmodule Mcp.Repos.Health.Migrations.AddAppleHealthQuantitySeriesEvidence do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS health_apple_quantity_series (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL
        REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      external_id TEXT NOT NULL CHECK (length(external_id) BETWEEN 1 AND 512),
      header_hash TEXT NOT NULL CHECK (length(header_hash) = 64),
      expected_point_count INTEGER NOT NULL CHECK (expected_point_count > 1),
      status TEXT NOT NULL DEFAULT 'staging'
        CHECK (status IN ('staging','validated','complete','tombstoned')),
      chunk_count INTEGER CHECK (chunk_count IS NULL OR chunk_count > 0),
      series_hash TEXT CHECK (series_hash IS NULL OR length(series_hash) = 64),
      source_object_id INTEGER UNIQUE
        REFERENCES health_source_objects(id) ON DELETE RESTRICT,
      first_transport_ref TEXT
        CHECK (first_transport_ref IS NULL OR length(first_transport_ref) <= 128),
      received_at INTEGER NOT NULL,
      validated_at INTEGER,
      completed_at INTEGER,
      tombstoned_at INTEGER,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_instance_id, external_id),
      CHECK (
        status IN ('staging','tombstoned') OR
        (chunk_count IS NOT NULL AND series_hash IS NOT NULL AND validated_at IS NOT NULL)
      ),
      CHECK (
        status != 'complete' OR
        (source_object_id IS NOT NULL AND completed_at IS NOT NULL)
      ),
      CHECK (status != 'tombstoned' OR tombstoned_at IS NOT NULL)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS health_apple_quantity_series_status_idx
    ON health_apple_quantity_series (status, updated_at)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS health_apple_quantity_series_chunks (
      series_id INTEGER NOT NULL
        REFERENCES health_apple_quantity_series(id) ON DELETE RESTRICT,
      chunk_index INTEGER NOT NULL CHECK (chunk_index >= 0),
      point_offset INTEGER NOT NULL CHECK (point_offset >= 0),
      point_count INTEGER NOT NULL CHECK (point_count BETWEEN 1 AND 2000),
      points_hash TEXT NOT NULL CHECK (length(points_hash) = 64),
      points_json TEXT NOT NULL CHECK (length(points_json) BETWEEN 1 AND 512000),
      first_started_at_us INTEGER NOT NULL,
      last_started_at_us INTEGER NOT NULL,
      received_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      PRIMARY KEY (series_id, chunk_index),
      UNIQUE (series_id, point_offset),
      CHECK (last_started_at_us >= first_started_at_us)
    )
    """)
  end

  def down, do: :ok
end
