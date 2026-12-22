defmodule Mcp.Repos.Environment.Migrations.AddSyncStateCursor do
  use Ecto.Migration

  # A resumable background walk needs to record where it got to. The location
  # backfill fills the hourly timeline forwards from a configured floor toward
  # the window the scheduled reconciliation already covers, and its position
  # cannot be derived from the data: every hour it writes is indistinguishable
  # from one the scheduled sync wrote, and `MIN(hour_at)` would be dragged to any
  # sparse old manual pin or imported observation rather than to the beginning of
  # contiguous coverage.
  #
  # The column is opaque per-sync state rather than a bare position, so a walk
  # can record what it was walking as well as how far it got. The location
  # backfill stores the floor, the cursor, and how many windows it had to fall
  # back on, because a configured floor that later moves has to be
  # distinguishable from a walk that has simply progressed past it.
  #
  # Additive and nullable, so every existing row and every other named sync is
  # unaffected. Guarded on `PRAGMA table_info` in both directions, following the
  # house pattern: this store is migrated at boot, and a migration that raises
  # against a database already carrying the column takes the node down before
  # any consumer starts.
  #
  # The guard also means the CHECK below is fixed at whatever a store first
  # applied: a store that ran an earlier draft of this same version keeps that
  # draft's bound, because the column is never re-added and SQLite cannot alter a
  # CHECK without rebuilding the table. No deployed store is in that position —
  # this version has never been on main, so production applies exactly what
  # ships here. A development store that ran a draft has to drop the column to
  # pick the shipped bound up, and will raise a constraint error until it does.
  #
  # 255 is chosen with headroom rather than fitted to today's payload, which is
  # two ISO dates, a small integer, and a window label — around 105 characters.

  def up do
    execute(fn ->
      unless column?("cursor") do
        repo().query!(
          """
          ALTER TABLE environment_sync_state
          ADD COLUMN cursor TEXT CHECK (cursor IS NULL OR length(cursor) <= 255)
          """,
          [],
          log: false
        )
      end
    end)
  end

  def down do
    execute(fn ->
      if column?("cursor") do
        repo().query!("ALTER TABLE environment_sync_state DROP COLUMN cursor", [], log: false)
      end
    end)
  end

  defp column?(name) do
    %{rows: rows} =
      repo().query!("PRAGMA table_info(environment_sync_state)", [], log: false)

    Enum.any?(rows, fn [_cid, column | _rest] -> column == name end)
  end
end
