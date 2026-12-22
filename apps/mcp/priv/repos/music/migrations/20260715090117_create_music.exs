defmodule Mcp.Repos.Music.Migrations.CreateMusic do
  use Ecto.Migration

  # Cumulative final schema. IF NOT EXISTS keeps the database adoptable in place.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS scrobbles (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL DEFAULT 'lastfm',
      event_fingerprint TEXT NOT NULL,
      occurrence INTEGER NOT NULL CHECK (occurrence > 0),
      scrobbled_at_uts INTEGER NOT NULL CHECK (scrobbled_at_uts >= 0),
      scrobbled_at TEXT NOT NULL,
      local_date TEXT NOT NULL,
      artist_name TEXT NOT NULL,
      artist_mbid TEXT,
      track_name TEXT NOT NULL,
      track_mbid TEXT,
      album_name TEXT,
      album_mbid TEXT,
      track_url TEXT,
      loved INTEGER CHECK (loved IS NULL OR loved IN (0, 1)),
      raw_payload TEXT NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source, event_fingerprint, occurrence)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_scrobbles_time_keyset
    ON scrobbles(scrobbled_at_uts DESC, id DESC)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_scrobbles_local_date
    ON scrobbles(local_date, scrobbled_at_uts)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_scrobbles_artist_track
    ON scrobbles(artist_name, track_name)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS sync_state (
      kind TEXT PRIMARY KEY,
      username TEXT,
      status TEXT,
      from_s INTEGER,
      to_s INTEGER,
      cursor_s INTEGER,
      target_s INTEGER,
      cutoff_s INTEGER,
      next_page INTEGER,
      total_pages INTEGER,
      total INTEGER,
      rows_imported INTEGER NOT NULL DEFAULT 0,
      pages_processed INTEGER,
      consecutive_errors INTEGER NOT NULL DEFAULT 0,
      last_row_count INTEGER,
      last_run_at INTEGER,
      last_success_at INTEGER,
      last_error TEXT,
      started_at INTEGER,
      completed_at INTEGER,
      metadata TEXT,
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER))
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS sync_state")
    execute("DROP TABLE IF EXISTS scrobbles")
  end
end
