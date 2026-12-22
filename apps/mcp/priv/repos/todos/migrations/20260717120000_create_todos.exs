defmodule Mcp.Repos.Todos.Migrations.CreateTodos do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS todos (
      id             INTEGER PRIMARY KEY AUTOINCREMENT,
      public_id      TEXT NOT NULL UNIQUE,
      uid            TEXT NOT NULL UNIQUE,
      title          TEXT NOT NULL,
      description    TEXT,
      status         TEXT NOT NULL CHECK (status IN ('proposed','open','in_progress','completed','cancelled')),
      priority       INTEGER,
      defer_at       TEXT,
      due_at         TEXT,
      completed_at   TEXT,
      project        TEXT,
      parent_id      TEXT,
      tags_json      TEXT NOT NULL DEFAULT '[]',
      recurrence     TEXT,
      deleted_at     TEXT,
      deletion_reason TEXT,
      local_revision INTEGER NOT NULL DEFAULT 1,
      sync_state     TEXT NOT NULL DEFAULT 'local_only'
        CHECK (sync_state IN ('local_only','clean','dirty','deleted','conflict','sync_error')),
      sync_error     TEXT,
      caldav_calendar TEXT,
      caldav_calendar_url TEXT,
      caldav_uid     TEXT,
      caldav_href    TEXT,
      caldav_etag    TEXT,
      caldav_sequence INTEGER NOT NULL DEFAULT 0,
      last_synced_at TEXT,
      created_at     TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
      updated_at     TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_todos_status_due ON todos(status, due_at)")
    execute("CREATE INDEX IF NOT EXISTS idx_todos_sync_state ON todos(sync_state)")
    execute("CREATE INDEX IF NOT EXISTS idx_todos_caldav_href ON todos(caldav_href)")

    execute(
      "CREATE INDEX IF NOT EXISTS idx_todos_caldav_calendar_url ON todos(caldav_calendar_url)"
    )

    execute("CREATE INDEX IF NOT EXISTS idx_todos_parent_id ON todos(parent_id)")

    execute("""
    CREATE TABLE IF NOT EXISTS todo_sync_runs (
      id              INTEGER PRIMARY KEY AUTOINCREMENT,
      started_at      TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
      finished_at     TEXT,
      status          TEXT NOT NULL,
      complete        INTEGER NOT NULL DEFAULT 0,
      pushed_count    INTEGER NOT NULL DEFAULT 0,
      pulled_count    INTEGER NOT NULL DEFAULT 0,
      tombstone_count INTEGER NOT NULL DEFAULT 0,
      conflict_count  INTEGER NOT NULL DEFAULT 0,
      error           TEXT
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_todo_sync_runs_started ON todo_sync_runs(started_at DESC)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS todo_sync_runs")
    execute("DROP TABLE IF EXISTS todos")
  end
end
