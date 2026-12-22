defmodule Mcp.Repos.Llm.Migrations.CreateLlmOverrides do
  use Ecto.Migration

  # §13.7 D4 — runtime per-context (per-MCP) model override, read FIRST by the
  # resolver. The model is ALWAYS re-validated against the config allow-list at
  # resolve time (no free-string steering / SSRF), so a stale/removed model is
  # ignored. `task` NULL = applies to all tasks for the context. Additive.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS llm_overrides (
      id         INTEGER PRIMARY KEY AUTOINCREMENT,
      context    TEXT NOT NULL,
      task       TEXT,
      model      TEXT NOT NULL,
      updated_at INTEGER NOT NULL,
      updated_by TEXT,
      UNIQUE(context, task)
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS llm_overrides")
  end
end
