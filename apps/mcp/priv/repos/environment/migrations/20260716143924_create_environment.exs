defmodule Mcp.Repos.Environment.Migrations.CreateEnvironment do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS places (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      canonical_label TEXT NOT NULL,
      country_code TEXT,
      latitude REAL NOT NULL CHECK (latitude >= -90 AND latitude <= 90),
      longitude REAL NOT NULL CHECK (longitude >= -180 AND longitude <= 180),
      timezone TEXT NOT NULL,
      provider TEXT NOT NULL,
      provider_id TEXT NOT NULL,
      home INTEGER NOT NULL DEFAULT 0 CHECK (home IN (0, 1)),
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      UNIQUE (provider, provider_id)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS places_canonical_label_index ON places(canonical_label)")

    execute(
      "CREATE UNIQUE INDEX IF NOT EXISTS places_one_home_index ON places(home) WHERE home = 1"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS location_hours (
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

    execute(
      "CREATE INDEX IF NOT EXISTS location_hours_place_id_index ON location_hours(place_id)"
    )

    execute("CREATE INDEX IF NOT EXISTS location_hours_source_index ON location_hours(source)")

    execute("""
    CREATE TABLE IF NOT EXISTS environment_hours (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      place_id INTEGER NOT NULL REFERENCES places(id) ON DELETE RESTRICT,
      observed_at INTEGER NOT NULL CHECK (observed_at % 3600 = 0),
      provider TEXT NOT NULL,
      temperature_2m REAL,
      apparent_temperature REAL,
      relative_humidity_2m REAL,
      precipitation REAL,
      rain REAL,
      snowfall REAL,
      weather_code INTEGER,
      cloud_cover REAL,
      wind_speed_10m REAL,
      wind_gusts_10m REAL,
      is_day INTEGER CHECK (is_day IS NULL OR is_day IN (0, 1)),
      sunshine_duration REAL,
      shortwave_radiation REAL,
      european_aqi REAL,
      pm10 REAL,
      pm2_5 REAL,
      carbon_monoxide REAL,
      nitrogen_dioxide REAL,
      sulphur_dioxide REAL,
      ozone REAL,
      aerosol_optical_depth REAL,
      dust REAL,
      uv_index REAL,
      alder_pollen REAL,
      birch_pollen REAL,
      grass_pollen REAL,
      mugwort_pollen REAL,
      olive_pollen REAL,
      ragweed_pollen REAL,
      fetched_at INTEGER NOT NULL,
      raw_weather TEXT,
      raw_air TEXT,
      UNIQUE (place_id, observed_at, provider)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS environment_hours_observed_at_index ON environment_hours(observed_at)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS environment_hours_place_observed_index ON environment_hours(place_id, observed_at)"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS environment_days (
      local_date TEXT PRIMARY KEY NOT NULL,
      primary_place_id INTEGER NOT NULL REFERENCES places(id) ON DELETE RESTRICT,
      locations TEXT NOT NULL DEFAULT '[]',
      sunshine_hours REAL,
      daylight_hours REAL,
      temperature_min_c REAL,
      temperature_mean_c REAL,
      temperature_max_c REAL,
      apparent_temperature_min_c REAL,
      apparent_temperature_mean_c REAL,
      apparent_temperature_max_c REAL,
      precipitation_sum_mm REAL,
      european_aqi_mean REAL,
      european_aqi_max REAL,
      pm2_5_mean_ug_m3 REAL,
      pm2_5_max_ug_m3 REAL,
      pm10_mean_ug_m3 REAL,
      pm10_max_ug_m3 REAL,
      nitrogen_dioxide_mean_ug_m3 REAL,
      nitrogen_dioxide_max_ug_m3 REAL,
      ozone_mean_ug_m3 REAL,
      ozone_max_ug_m3 REAL,
      alder_pollen_max_grains_m3 REAL,
      birch_pollen_max_grains_m3 REAL,
      grass_pollen_max_grains_m3 REAL,
      mugwort_pollen_max_grains_m3 REAL,
      olive_pollen_max_grains_m3 REAL,
      ragweed_pollen_max_grains_m3 REAL,
      location_hours INTEGER NOT NULL DEFAULT 0 CHECK (location_hours >= 0),
      weather_hours INTEGER NOT NULL DEFAULT 0 CHECK (weather_hours >= 0),
      air_quality_hours INTEGER NOT NULL DEFAULT 0 CHECK (air_quality_hours >= 0),
      pollen_hours INTEGER NOT NULL DEFAULT 0 CHECK (pollen_hours >= 0),
      missing TEXT NOT NULL DEFAULT '[]',
      provider TEXT NOT NULL,
      attribution TEXT NOT NULL,
      modeled INTEGER NOT NULL DEFAULT 1 CHECK (modeled IN (0, 1)),
      updated_at INTEGER NOT NULL
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS environment_days_primary_place_id_index ON environment_days(primary_place_id)"
    )

    execute("""
    CREATE TABLE IF NOT EXISTS environment_sync_state (
      name TEXT PRIMARY KEY NOT NULL,
      last_run_at INTEGER NOT NULL,
      last_success_at INTEGER,
      last_error TEXT,
      last_row_count INTEGER CHECK (last_row_count IS NULL OR last_row_count >= 0)
    )
    """)
  end

  def down do
    for table <-
          ~w(environment_sync_state environment_days environment_hours location_hours places) do
      execute("DROP TABLE IF EXISTS #{table}")
    end
  end
end
