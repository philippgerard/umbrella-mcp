defmodule Mcp.Repos.Health.Migrations.AddSleepProjectorGroupInstantIndex do
  use Ecto.Migration

  # Read-path index only. No table, column, or row is created or changed, so like
  # the other index migration this one has a real `down`: dropping an index
  # cannot lose accepted health evidence.
  #
  # `SleepProjector.load_samples!/3` selects one source/producer/device group's
  # sleep samples over a time window and orders them by start instant. Both the
  # range predicate and the ordering are expressed as
  # `unixepoch(started_at, 'subsec')`, a function call on an ISO-8601 TEXT
  # column, which no plain column index can serve. Measured against the real
  # schema before this index, SQLite could only narrow to the device group and
  # then had to evaluate the expression per row and sort every survivor:
  #
  #   SEARCH so USING INDEX idx_health_source_objects_device
  #     (source_instance_id=? AND producer=? AND device_id=?)
  #   USE TEMP B-TREE FOR ORDER BY
  #
  # For a producer with a large history that exhausted the checkout deadline, and
  # the derived-sleep backfill stalled with `Exqlite.Error: interrupted` at the
  # same object on every scheduled run. That deadline covers the whole step
  # transaction rather than one statement, so the traceback named this read
  # without proving it was the slow one. With this index the same plan becomes a
  # range seek and the sort disappears entirely:
  #
  #   SEARCH so USING INDEX idx_health_source_objects_group_instant
  #     (source_instance_id=? AND producer=? AND device_id=? AND resource_kind=?
  #      AND projection_state=? AND <expr><?)
  #
  # Indexing the epoch expression rather than the raw column is the same choice
  # the bounded-read indexes already make, and for the same reason: fractional
  # precision varies by producer, so text collation is not chronological.
  #
  # Building this index computes the expression once per retained row, so on a
  # large adopted store it takes noticeably longer than a plain column index.
  #
  # Superseded by 20260804190000, which adds `unixepoch(ended_at, 'subsec')` to
  # the key. The window's lower edge is expressed on `ended_at`, so this key
  # bounds the read only from above and leaves it linear in the history stored
  # before the window.

  @indexes [
    {"idx_health_source_objects_group_instant",
     """
     CREATE INDEX IF NOT EXISTS idx_health_source_objects_group_instant
     ON health_source_objects(
       source_instance_id, producer, device_id, resource_kind, projection_state,
       unixepoch(started_at, 'subsec'), id)
     WHERE is_current = 1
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
