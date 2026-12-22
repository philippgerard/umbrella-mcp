defmodule Mcp.Repos.Scalable.Migrations.CreateScalableOauth do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS scalable_oauth_registrations (
      id                       INTEGER PRIMARY KEY CHECK (id = 1),
      client_id                TEXT NOT NULL,
      redirect_uri             TEXT NOT NULL,
      client_id_issued_at      INTEGER,
      registered_at            INTEGER NOT NULL,
      updated_at               INTEGER NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS scalable_oauth_tokens (
      id            INTEGER PRIMARY KEY CHECK (id = 1),
      access_token  BLOB NOT NULL,
      refresh_token BLOB,
      token_type    TEXT NOT NULL,
      scope         TEXT,
      expires_at    INTEGER,
      obtained_at   INTEGER NOT NULL,
      updated_at    INTEGER NOT NULL,
      last_error    TEXT,
      last_error_at INTEGER
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS scalable_oauth_states (
      state         TEXT PRIMARY KEY,
      code_verifier BLOB NOT NULL,
      created_at    INTEGER NOT NULL,
      expires_at    INTEGER NOT NULL
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS scalable_oauth_states_expires_at_index
    ON scalable_oauth_states (expires_at)
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS scalable_oauth_states_expires_at_index")
    execute("DROP TABLE IF EXISTS scalable_oauth_states")
    execute("DROP TABLE IF EXISTS scalable_oauth_tokens")
    execute("DROP TABLE IF EXISTS scalable_oauth_registrations")
  end
end
