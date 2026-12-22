defmodule Mcp.Repos.Health.Migrations.WidenSleepSessionDatingState do
  use Ecto.Migration

  # `dating_state` was constrained to ('wake_day','timezone_unknown') because
  # those were the only two things the projector could say: the evidence dated
  # itself, or it could not be dated. Projector version 2 adds two derived bases
  # — the hourly location timeline, and the declared home place — and each has to
  # be nameable, because a derived date that is indistinguishable from an
  # evidenced one is worse than no date at all.
  #
  # SQLite cannot alter a CHECK constraint, so this is an explicit exception to
  # the additive/`IF NOT EXISTS` rule in AGENTS.md: the documented 12-step
  # rebuild, copying every row into a widened table.
  #
  # THE DANGEROUS PART, and why this migration is shaped the way it is.
  # `health_apple_sleep_session_segments` and `_inputs` both reference this table
  # ON DELETE CASCADE, so the `DROP TABLE` deletes all of their rows unless
  # foreign keys are genuinely off. Two obvious ways to turn them off do not
  # work here:
  #
  #   * `PRAGMA foreign_keys = OFF` alone. Ecto wraps `up/0` in a transaction
  #     (ecto_sqlite3 reports supports_ddl_transaction?), and SQLite ignores that
  #     pragma inside a transaction. The cascade fires silently: no error,
  #     `PRAGMA foreign_key_check` empty, `integrity_check` still "ok", and both
  #     child tables simply end up empty.
  #   * `@disable_ddl_transaction true` alone. `Ecto.Migration.execute/1` queues
  #     statements and the runner flushes each as a separate query, so at a pool
  #     size above one the pragma lands on a different connection than the DROP.
  #
  # So the rebuild holds ONE connection for the whole sequence, sets the pragma
  # on that connection, and restores it in an `after` so a raise can never return
  # a foreign-keys-off connection to the pool. The inner transaction keeps the
  # rebuild atomic. `PRAGMA foreign_key_check` at the end refuses to let a
  # silently broken result through.
  #
  # The consistency checks are generalised rather than dropped. Previously only
  # `wake_day` had to carry a day and a timezone; now every dated state must, and
  # `timezone_unknown` must still carry neither.

  @disable_ddl_transaction true

  @dated ~w(wake_day inferred_from_location assumed_home_zone)

  # Named explicitly rather than `SELECT *` so a column-order difference between
  # the two tables is a compile-time-visible mistake instead of silently shifted
  # data, matching the location_hours rebuild.
  @columns ~w(
    id source_instance_id producer device_id session_key window_date sleep_day
    dating_state timezone started_at ended_at started_at_us ended_at_us
    container_state stage_state coverage_state completeness resolution_state
    in_bed_duration_s asleep_duration_s awake_duration_s segment_count
    unmapped_segment_count overlap_conflict_count gap_count lineage_group
    lineage_conflict_group_count input_count projector_version input_hash
    computed_at created_at
  )

  def up do
    repo = repo()

    repo.checkout(fn ->
      run!(repo, "PRAGMA foreign_keys = OFF")

      try do
        {:ok, _} = repo.transaction(fn -> rebuild!(repo) end)
      after
        run!(repo, "PRAGMA foreign_keys = ON")
      end

      [] = Ecto.Adapters.SQL.query!(repo, "PRAGMA foreign_key_check", []).rows
    end)
  end

  defp rebuild!(repo) do
    columns = Enum.join(@columns, ", ")

    run!(repo, """
    CREATE TABLE health_apple_sleep_sessions_new (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL
        REFERENCES health_source_instances(id) ON DELETE RESTRICT,
      producer TEXT NOT NULL CHECK (length(producer) BETWEEN 1 AND 120),
      device_id TEXT NOT NULL DEFAULT '' CHECK (length(device_id) <= 256),
      session_key TEXT NOT NULL CHECK (length(session_key) BETWEEN 1 AND 256),
      window_date TEXT NOT NULL CHECK (length(window_date) = 10),
      sleep_day TEXT CHECK (sleep_day IS NULL OR length(sleep_day) = 10),
      dating_state TEXT NOT NULL CHECK (
        dating_state IN ('wake_day','inferred_from_location','assumed_home_zone','timezone_unknown')
      ),
      timezone TEXT CHECK (timezone IS NULL OR length(timezone) BETWEEN 1 AND 80),
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      started_at_us INTEGER NOT NULL,
      ended_at_us INTEGER NOT NULL,
      container_state TEXT NOT NULL
        CHECK (container_state IN ('anchored','anchor_overlap','stages_only')),
      stage_state TEXT NOT NULL CHECK (stage_state IN ('disjoint','overlapping','none')),
      coverage_state TEXT NOT NULL
        CHECK (coverage_state IN ('anchored_full','anchored_partial','stages_only','unknown')),
      completeness TEXT NOT NULL
        CHECK (completeness IN ('complete','partial','unknown','stale')),
      resolution_state TEXT NOT NULL
        CHECK (resolution_state IN ('resolved','lineage_conflict')),
      in_bed_duration_s INTEGER CHECK (in_bed_duration_s IS NULL OR in_bed_duration_s >= 0),
      asleep_duration_s INTEGER CHECK (asleep_duration_s IS NULL OR asleep_duration_s >= 0),
      awake_duration_s INTEGER CHECK (awake_duration_s IS NULL OR awake_duration_s >= 0),
      segment_count INTEGER NOT NULL CHECK (segment_count >= 0),
      unmapped_segment_count INTEGER NOT NULL CHECK (unmapped_segment_count >= 0),
      overlap_conflict_count INTEGER NOT NULL CHECK (overlap_conflict_count >= 0),
      gap_count INTEGER NOT NULL CHECK (gap_count >= 0),
      lineage_group TEXT CHECK (lineage_group IS NULL OR length(lineage_group) = 64),
      lineage_conflict_group_count INTEGER NOT NULL
        CHECK (lineage_conflict_group_count >= 0),
      input_count INTEGER NOT NULL CHECK (input_count > 0),
      projector_version INTEGER NOT NULL CHECK (projector_version > 0),
      input_hash TEXT NOT NULL CHECK (length(input_hash) = 64),
      computed_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_instance_id, producer, device_id, session_key, projector_version),
      CHECK (ended_at_us >= started_at_us),
      CHECK (
        dating_state NOT IN ('#{Enum.join(@dated, "','")}')
        OR (sleep_day IS NOT NULL AND timezone IS NOT NULL)
      ),
      CHECK (dating_state != 'timezone_unknown' OR sleep_day IS NULL)
    )
    """)

    run!(repo, """
    INSERT INTO health_apple_sleep_sessions_new (#{columns})
    SELECT #{columns} FROM health_apple_sleep_sessions
    """)

    run!(repo, "DROP TABLE health_apple_sleep_sessions")
    run!(repo, "ALTER TABLE health_apple_sleep_sessions_new RENAME TO health_apple_sleep_sessions")

    for statement <- [
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_sessions_window ON health_apple_sleep_sessions(window_date, started_at_us, id)",
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_sessions_group ON health_apple_sleep_sessions(source_instance_id, producer, device_id, window_date)",
          "CREATE INDEX IF NOT EXISTS idx_health_apple_sleep_sessions_lineage ON health_apple_sleep_sessions(lineage_group) WHERE lineage_group IS NOT NULL"
        ] do
      run!(repo, statement)
    end
  end

  defp run!(repo, sql), do: Ecto.Adapters.SQL.query!(repo, sql, [])

  # Health evidence is forward-only. Narrowing the constraint again would reject
  # rows a later deploy would otherwise reuse, and this rebuilds derived state the
  # projector can recompose in either direction.
  def down, do: :ok
end
