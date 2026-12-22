defmodule Mcp.Repos.Persona.Migrations.CreatePersona do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS agent_profiles (
      agent_id TEXT PRIMARY KEY,
      display_name TEXT NOT NULL,
      role_code TEXT NOT NULL,
      profile_version TEXT NOT NULL,
      baseline_json TEXT NOT NULL,
      expression_json TEXT NOT NULL,
      inserted_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS agent_daily_states (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      agent_id TEXT NOT NULL REFERENCES agent_profiles(agent_id) ON DELETE RESTRICT,
      local_date TEXT NOT NULL,
      timezone TEXT NOT NULL,
      seed TEXT NOT NULL,
      generator_version TEXT NOT NULL,
      archetype_code TEXT NOT NULL,
      headline TEXT NOT NULL,
      self_report TEXT NOT NULL,
      archetype_json TEXT NOT NULL,
      axes_json TEXT NOT NULL,
      phases_json TEXT NOT NULL,
      carryover_json TEXT NOT NULL DEFAULT '{}',
      generated_at INTEGER NOT NULL,
      inserted_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      UNIQUE (agent_id, local_date)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS agent_daily_states_date_index
    ON agent_daily_states(local_date DESC, agent_id)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS persona_rituals (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      agent_id TEXT NOT NULL REFERENCES agent_profiles(agent_id) ON DELETE RESTRICT,
      ritual_code TEXT NOT NULL,
      source TEXT NOT NULL,
      client_request_id TEXT NOT NULL,
      local_date TEXT NOT NULL,
      performed_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      definition_json TEXT NOT NULL,
      modifiers_json TEXT NOT NULL,
      narrative TEXT NOT NULL,
      inserted_at INTEGER NOT NULL,
      CHECK (expires_at > performed_at),
      UNIQUE (source, client_request_id)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS persona_rituals_agent_active_index
    ON persona_rituals(agent_id, expires_at DESC, performed_at DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS persona_rituals")
    execute("DROP TABLE IF EXISTS agent_daily_states")
    execute("DROP TABLE IF EXISTS agent_profiles")
  end
end
