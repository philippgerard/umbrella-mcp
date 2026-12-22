defmodule Mcp.Repos.Health.Migrations.AddHealthResolverReadIndexes do
  use Ecto.Migration

  def up do
    execute("""
    CREATE INDEX IF NOT EXISTS idx_health_ingest_batch_objects_source_batch
    ON health_ingest_batch_objects(source_object_id, batch_id)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_health_daily_projections_day_current
    ON health_daily_projections(local_date, projector_version, metric_id)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_health_assessments_day_source
    ON health_provider_assessments(local_date, assessment_id, source_object_id)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_health_sessions_day_started
    ON health_sessions(local_date, started_at, source_object_id)
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS idx_health_sessions_day_started")
    execute("DROP INDEX IF EXISTS idx_health_assessments_day_source")
    execute("DROP INDEX IF EXISTS idx_health_daily_projections_day_current")
    execute("DROP INDEX IF EXISTS idx_health_ingest_batch_objects_source_batch")
  end
end
