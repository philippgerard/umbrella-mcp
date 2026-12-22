defmodule Mcp.Repos.Auth.Migrations.CreateOauthAuthorizationRequests do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS oauth_authorization_requests (
      id TEXT PRIMARY KEY NOT NULL,
      client_id TEXT NOT NULL,
      client_name TEXT,
      redirect_uri TEXT NOT NULL,
      code_challenge TEXT NOT NULL,
      code_challenge_method TEXT NOT NULL,
      requested_scope TEXT,
      selected_scope TEXT,
      resource TEXT NOT NULL,
      state TEXT,
      status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'prepared', 'consumed', 'denied')),
      passkey_required INTEGER NOT NULL DEFAULT 0,
      challenge BLOB,
      challenge_expires_at INTEGER,
      authentication_method TEXT,
      credential_id TEXT,
      expires_at INTEGER NOT NULL,
      consumed_at INTEGER,
      inserted_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS oauth_authorization_requests_status_expires_at_index
    ON oauth_authorization_requests (status, expires_at)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS oauth_authorization_requests")
  end
end
