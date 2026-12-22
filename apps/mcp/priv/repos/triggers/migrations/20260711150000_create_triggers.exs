defmodule Mcp.Repos.Triggers.Migrations.CreateTriggers do
  use Ecto.Migration

  # New context; house IF NOT EXISTS + cumulative-schema convention. The schema
  # carries BOTH trigger kinds from day one (event + condition) so the condition
  # engine lands later without a migration.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS triggers (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT NOT NULL,
      enabled INTEGER NOT NULL DEFAULT 1,
      kind TEXT NOT NULL,
      event_topic TEXT,
      filters TEXT NOT NULL DEFAULT '[]',
      once_per_subject INTEGER NOT NULL DEFAULT 0,
      metric TEXT,
      metric_args TEXT,
      op TEXT,
      threshold TEXT,
      poll_interval_minutes INTEGER,
      next_poll_at TEXT,
      state TEXT NOT NULL DEFAULT 'ok',
      last_value TEXT,
      refire_after_hours INTEGER,
      action TEXT NOT NULL,
      payload_template TEXT NOT NULL DEFAULT '',
      cooldown_minutes INTEGER NOT NULL DEFAULT 0,
      last_fired_at TEXT,
      last_status TEXT,
      last_detail TEXT,
      fire_count INTEGER NOT NULL DEFAULT 0,
      inserted_at TEXT NOT NULL DEFAULT (datetime('now')),
      updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS triggers_name_index ON triggers(name)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_triggers_topic ON triggers(event_topic)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS trigger_fires (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      trigger_id INTEGER NOT NULL,
      subject TEXT,
      snapshot TEXT,
      action_status TEXT NOT NULL,
      detail TEXT,
      duration_ms INTEGER,
      test INTEGER NOT NULL DEFAULT 0,
      fired_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_trigger_fires_trigger
    ON trigger_fires(trigger_id, id DESC)
    """)

    # Seed the flagship example DISABLED — an operator reviews the prompt and
    # chooses a confirmation channel before enabling it. OR IGNORE keeps this
    # idempotent across redeploys (unique name) and never resurrects it if the
    # operator deletes it, except on a fresh database.
    execute("""
    INSERT OR IGNORE INTO triggers
      (name, enabled, kind, event_topic, filters, once_per_subject, action,
       payload_template, cooldown_minutes)
    VALUES
      ('lab-report-to-health', 0, 'event', 'vault.document.classified',
       '[{"field":"doctype","op":"eq","value":"lab_report"}]', 1, 'prompt',
       'A new lab report was filed in the documents vault: "{{title}}" (vault document {{id}}, {{page_count}} pages, dated {{doc_date}}). Read the extracted text with vault_get_document, then add the blood markers to the health context via health_upsert_blood_panel with source "vault" and source_event_id "doc-{{id}}" (idempotent - re-running replaces the same panel). Ground marker names in health_list_markers. Stop before writing when a value is ambiguous or implausible and request confirmation through the operator-configured workflow.',
       0)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS trigger_fires")
    execute("DROP TABLE IF EXISTS triggers")
  end
end
