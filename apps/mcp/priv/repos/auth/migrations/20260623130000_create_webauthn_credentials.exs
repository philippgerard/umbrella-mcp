defmodule Mcp.Repos.Auth.Migrations.CreateWebauthnCredentials do
  use Ecto.Migration

  # Additive (IF NOT EXISTS) — the live oauth.db keeps working across deploys.
  # The owner's enrolled passkeys (§13.2): one row per authenticator. Used for
  # Console login step-up and the §13.5 approval ceremony. `public_key` is the
  # COSE key map, term_to_binary-encoded; `credential_id` is base64url of the raw
  # WebAuthn credential id (the unique handle).
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS webauthn_credentials (
      id            INTEGER PRIMARY KEY AUTOINCREMENT,
      credential_id TEXT NOT NULL UNIQUE,
      public_key    BLOB NOT NULL,
      aaguid        TEXT,
      sign_count    INTEGER NOT NULL DEFAULT 0,
      label         TEXT,
      transports    TEXT,
      created_at    INTEGER NOT NULL,
      last_used_at  INTEGER
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS webauthn_credentials")
  end
end
