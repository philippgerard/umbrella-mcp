defmodule Mcp.Repos.Health.Migrations.AddHealthBoundedReadIndexes do
  use Ecto.Migration

  # Read-path indexes only. No table, column, or row is created or changed, so
  # unlike the forward-only Health table migrations this one has a real `down`:
  # dropping an index cannot lose accepted health evidence.
  #
  # `unixepoch(started_at, 'subsec')` is indexed rather than the raw column
  # because `health_observations.started_at` is ISO-8601 TEXT whose fractional
  # precision varies by producer. Text collation is therefore not chronological
  # ("...:00.500Z" sorts before "...:00Z"), which would corrupt both keyset
  # pagination order and instant range filters. The repository already indexes a
  # date expression this way in the blood-panel instant index.

  @indexes [
    {"idx_health_observations_metric_page",
     """
     CREATE INDEX IF NOT EXISTS idx_health_observations_metric_page
     ON health_observations(metric_id, local_date, unixepoch(started_at, 'subsec'), id)
     """},
    {"idx_health_observations_source_object",
     """
     CREATE INDEX IF NOT EXISTS idx_health_observations_source_object
     ON health_observations(source_object_id, metric_id)
     """},
    {"idx_health_source_objects_state",
     """
     CREATE INDEX IF NOT EXISTS idx_health_source_objects_state
     ON health_source_objects(source_instance_id, resource_kind, projection_state)
     """},
    {"idx_health_source_objects_kind_date",
     """
     CREATE INDEX IF NOT EXISTS idx_health_source_objects_kind_date
     ON health_source_objects(source_instance_id, resource_kind, local_date)
     WHERE is_current = 1
     """},
    {"idx_health_source_objects_device",
     """
     CREATE INDEX IF NOT EXISTS idx_health_source_objects_device
     ON health_source_objects(source_instance_id, producer, device_id)
     """}
  ]

  def up do
    for {_name, statement} <- @indexes, do: execute(statement)
  end

  def down do
    for {name, _statement} <- Enum.reverse(@indexes),
        do: execute("DROP INDEX IF EXISTS #{name}")
  end
end
