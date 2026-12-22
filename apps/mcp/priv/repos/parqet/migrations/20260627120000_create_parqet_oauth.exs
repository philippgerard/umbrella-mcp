defmodule Mcp.Repos.Parqet.Migrations.CreateParqetOauth do
  use Ecto.Migration

  # Outbound Parqet Connect OAuth (the push/remote-read tier). These three tables
  # were intentionally omitted from the initial parqet adoption migration until
  # the push layer was wired; this wires it. DDL matches the predecessor's
  # 0001_init / 0003_token_health VERBATIM (ISO-string timestamps, single-row
  # id=1 stores) so a live parqet.db adopted from the retired TS app keeps its
  # existing parqet_tokens row — including a still-valid refresh token — readable
  # in place. IF NOT EXISTS, so adopting such a file is a no-op here.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS parqet_tokens (
      id            INTEGER PRIMARY KEY CHECK (id = 1),
      access_token  TEXT NOT NULL,
      refresh_token TEXT,
      token_type    TEXT,
      scope         TEXT,
      expires_at    TEXT,
      obtained_at   TEXT NOT NULL,
      updated_at    TEXT NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS parqet_oauth_state (
      state         TEXT PRIMARY KEY,
      code_verifier TEXT NOT NULL,
      created_at    TEXT NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS parqet_token_health (
      id                   INTEGER PRIMARY KEY CHECK (id = 1),
      last_keepalive_at    TEXT,
      last_refresh_at      TEXT,
      last_status          TEXT,
      last_detail          TEXT,
      consecutive_failures INTEGER NOT NULL DEFAULT 0,
      updated_at           TEXT
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS parqet_token_health")
    execute("DROP TABLE IF EXISTS parqet_oauth_state")
    execute("DROP TABLE IF EXISTS parqet_tokens")
  end
end
