defmodule Mcp.Repos.Environment.Migrations.AddLocationObservations do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS location_observations (
      event_uid TEXT PRIMARY KEY NOT NULL CHECK (length(event_uid) = 64),
      source TEXT NOT NULL CHECK (length(source) <= 64),
      source_topic TEXT CHECK (source_topic IS NULL OR length(source_topic) <= 255),
      tracker_id TEXT CHECK (tracker_id IS NULL OR length(tracker_id) <= 32),
      event_type TEXT NOT NULL CHECK (event_type IN ('location', 'transition')),
      observed_at INTEGER NOT NULL CHECK (observed_at >= 0),
      received_at INTEGER NOT NULL CHECK (received_at >= 0),
      latitude REAL NOT NULL CHECK (latitude >= -90 AND latitude <= 90),
      longitude REAL NOT NULL CHECK (longitude >= -180 AND longitude <= 180),
      accuracy_m REAL CHECK (accuracy_m IS NULL OR (accuracy_m >= 0 AND accuracy_m <= 100000)),
      altitude_m REAL CHECK (altitude_m IS NULL OR (altitude_m >= -10000 AND altitude_m <= 100000)),
      velocity_kmh REAL CHECK (velocity_kmh IS NULL OR (velocity_kmh >= 0 AND velocity_kmh <= 10000)),
      vertical_accuracy_m REAL CHECK (vertical_accuracy_m IS NULL OR (vertical_accuracy_m >= 0 AND vertical_accuracy_m <= 100000)),
      battery_percent REAL CHECK (battery_percent IS NULL OR (battery_percent >= 0 AND battery_percent <= 100)),
      course_deg REAL CHECK (course_deg IS NULL OR (course_deg >= 0 AND course_deg <= 360)),
      connection TEXT CHECK (connection IS NULL OR length(connection) <= 32),
      trigger TEXT CHECK (trigger IS NULL OR length(trigger) <= 32),
      transition_event TEXT CHECK (transition_event IS NULL OR transition_event IN ('enter', 'leave')),
      waypoint TEXT CHECK (waypoint IS NULL OR length(waypoint) <= 255),
      raw_payload TEXT NOT NULL CHECK (length(CAST(raw_payload AS BLOB)) <= 65536),
      place_id INTEGER NOT NULL REFERENCES places(id) ON DELETE RESTRICT
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS location_observations_observed_at_index ON location_observations(observed_at)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS location_observations_place_id_index ON location_observations(place_id)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS location_observations_source_index ON location_observations(source)"
    )

    rebuild_location_hours_with_observation_source()
  end

  def down do
    execute("DROP TABLE IF EXISTS location_observations")
  end

  defp rebuild_location_hours_with_observation_source do
    execute("DROP TABLE IF EXISTS location_hours_new")

    execute("""
    CREATE TABLE IF NOT EXISTS location_hours_new (
      hour_at INTEGER PRIMARY KEY CHECK (hour_at % 3600 = 0),
      place_id INTEGER NOT NULL REFERENCES places(id) ON DELETE RESTRICT,
      source TEXT NOT NULL CHECK (source IN ('manual', 'observation', 'calendar', 'carry_forward', 'home')),
      confidence TEXT NOT NULL CHECK (confidence IN ('high', 'medium', 'low')),
      reason TEXT CHECK (reason IS NULL OR length(reason) <= 500),
      evidence_uid TEXT CHECK (evidence_uid IS NULL OR length(evidence_uid) <= 255),
      evidence_href TEXT CHECK (evidence_href IS NULL OR length(evidence_href) <= 2048),
      evidence_etag TEXT CHECK (evidence_etag IS NULL OR length(evidence_etag) <= 512),
      anchor_at INTEGER,
      manual INTEGER NOT NULL DEFAULT 0 CHECK (manual IN (0, 1)),
      updated_at INTEGER NOT NULL,
      CHECK ((source = 'manual' AND manual = 1) OR (source <> 'manual' AND manual = 0))
    )
    """)

    execute("""
    INSERT INTO location_hours_new (
      hour_at,
      place_id,
      source,
      confidence,
      reason,
      evidence_uid,
      evidence_href,
      evidence_etag,
      anchor_at,
      manual,
      updated_at
    )
    SELECT
      hour_at,
      place_id,
      CASE source WHEN 'owntracks' THEN 'observation' ELSE source END,
      confidence,
      reason,
      evidence_uid,
      evidence_href,
      evidence_etag,
      anchor_at,
      manual,
      updated_at
    FROM location_hours
    """)

    execute("DROP TABLE location_hours")
    execute("ALTER TABLE location_hours_new RENAME TO location_hours")

    execute(
      "CREATE INDEX IF NOT EXISTS location_hours_place_id_index ON location_hours(place_id)"
    )

    execute("CREATE INDEX IF NOT EXISTS location_hours_source_index ON location_hours(source)")
  end
end
