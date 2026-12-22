defmodule Mcp.Repos.Persona.Migrations.AddPersonaV2CompositionsEpisodesAndSignals do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS persona_episode_chapters (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      agent_id TEXT NOT NULL REFERENCES agent_profiles(agent_id) ON DELETE RESTRICT,
      chapter_index INTEGER NOT NULL,
      episode_code TEXT,
      starts_on TEXT,
      ends_on TEXT,
      seed TEXT NOT NULL,
      generator_version TEXT NOT NULL,
      catalog_version TEXT NOT NULL,
      definition_json TEXT NOT NULL,
      stages_json TEXT NOT NULL,
      inserted_at INTEGER NOT NULL,
      CHECK (
        (episode_code IS NULL AND starts_on IS NULL AND ends_on IS NULL)
        OR
        (
          episode_code IS NOT NULL
          AND starts_on IS NOT NULL
          AND ends_on IS NOT NULL
          AND ends_on >= starts_on
        )
      ),
      UNIQUE (agent_id, chapter_index)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS persona_episode_chapters_agent_window_index
    ON persona_episode_chapters(agent_id, starts_on, ends_on)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS persona_daily_compositions (
      daily_state_id INTEGER PRIMARY KEY
        REFERENCES agent_daily_states(id) ON DELETE CASCADE,
      agent_id TEXT NOT NULL REFERENCES agent_profiles(agent_id) ON DELETE RESTRICT,
      local_date TEXT NOT NULL,
      schema_version INTEGER NOT NULL DEFAULT 2,
      catalog_version TEXT NOT NULL,
      scheduler_version TEXT NOT NULL,
      facets_json TEXT NOT NULL,
      episode_json TEXT NOT NULL DEFAULT '{}',
      combination_fingerprint TEXT NOT NULL,
      selection_trace_json TEXT NOT NULL,
      inserted_at INTEGER NOT NULL,
      CHECK (schema_version >= 2),
      UNIQUE (agent_id, local_date)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS persona_daily_compositions_agent_date_index
    ON persona_daily_compositions(agent_id, local_date DESC)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS persona_daily_compositions_fingerprint_index
    ON persona_daily_compositions(agent_id, combination_fingerprint, local_date DESC)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS persona_signals (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      agent_id TEXT NOT NULL REFERENCES agent_profiles(agent_id) ON DELETE RESTRICT,
      signal_code TEXT NOT NULL,
      source TEXT NOT NULL,
      client_request_id TEXT NOT NULL,
      occurred_at INTEGER NOT NULL,
      starts_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      definition_json TEXT NOT NULL,
      modifiers_json TEXT NOT NULL,
      inserted_at INTEGER NOT NULL,
      CHECK (expires_at > starts_at),
      UNIQUE (source, client_request_id)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS persona_signals_agent_active_index
    ON persona_signals(agent_id, expires_at DESC, starts_at DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS persona_signals")
    execute("DROP TABLE IF EXISTS persona_daily_compositions")
    execute("DROP TABLE IF EXISTS persona_episode_chapters")
  end
end
