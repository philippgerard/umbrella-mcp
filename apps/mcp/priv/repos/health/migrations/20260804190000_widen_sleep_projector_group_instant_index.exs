defmodule Mcp.Repos.Health.Migrations.WidenSleepProjectorGroupInstantIndex do
  use Ecto.Migration

  # Read-path index only, like 20260804180000 which it supersedes. No table,
  # column, or row is created or changed, so `down` is real: it restores the
  # previous definition rather than leaving the read unindexed.
  #
  # 20260804180000 indexed `unixepoch(started_at, 'subsec')` and stopped there.
  # That serves the group equality prefix, the ORDER BY, and the window's UPPER
  # edge — but `SleepProjector.load_samples!/3` expresses the LOWER edge as
  # `unixepoch(ended_at, 'subsec') >= ?`, which the index did not carry. With no
  # lower bound on the indexed expression SQLite seeked to the start of the
  # group's range — its oldest retained row — and walked forward to the window's
  # upper bound, fetching every walked entry from the table purely to evaluate
  # `ended_at`. Cost was therefore linear in the history stored *before* the
  # window, on a backfill that walks windows forward through a long history.
  #
  # Adding the second expression lets that filter be evaluated from the index
  # entry, so rows outside the window are rejected without a table lookup. The
  # walk itself is unchanged and the cost stays linear in history-before-window;
  # what drops is the constant, because the per-row table seek disappears.
  # Measured through the app's own Exqlite (SQLite 3.53.3) on a 960,258-row
  # store whose largest source/producer/device group holds 500,000 sleep
  # samples, taking the deepest window of that group:
  #
  #   load_samples!/3     470.7 ms -> 71.2 ms
  #   boundary_clean?/3   699.6 ms -> 110.8 ms   (called up to 8x per window)
  #
  # Result sets are byte-identical before and after; this only changes how they
  # are reached.
  #
  # The trailing position matters. `id` must stay ahead of the ended-at
  # expression: the read orders by `unixepoch(started_at, 'subsec'), so.id`, and
  # placing the new expression between them costs SQLite the last ORDER BY term
  # and reintroduces `USE TEMP B-TREE FOR LAST TERM OF ORDER BY` — measured, not
  # assumed.
  #
  # `CREATE INDEX IF NOT EXISTS` cannot redefine an index that already exists
  # under the same name, so this drops first. Both statements are index-only and
  # the migrator runs before Oban starts, so no scheduled read observes the gap.
  # Building it computes both expressions once per retained row: ~4.1 s for
  # 960k rows on the measurement host, and it grew that index by 12.7%.

  @name "idx_health_source_objects_group_instant"

  @widened """
  CREATE INDEX IF NOT EXISTS #{@name}
  ON health_source_objects(
    source_instance_id, producer, device_id, resource_kind, projection_state,
    unixepoch(started_at, 'subsec'), id, unixepoch(ended_at, 'subsec'))
  WHERE is_current = 1
  """

  @previous """
  CREATE INDEX IF NOT EXISTS #{@name}
  ON health_source_objects(
    source_instance_id, producer, device_id, resource_kind, projection_state,
    unixepoch(started_at, 'subsec'), id)
  WHERE is_current = 1
  """

  def up do
    execute("DROP INDEX IF EXISTS #{@name}")
    execute(@widened)
  end

  def down do
    execute("DROP INDEX IF EXISTS #{@name}")
    execute(@previous)
  end
end
