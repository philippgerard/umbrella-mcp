defmodule Mcp.Repos.Email.Migrations.CreateEmail do
  use Ecto.Migration

  # Greenfield Email context (§10.3). The only durable local state is the send
  # ledger: one row per transmit attempt. `client_request_id` is UNIQUE so a
  # re-staged/retried send is exactly-once (the executor returns the existing
  # outcome instead of re-transmitting). All IF NOT EXISTS / additive so adopting
  # an existing email.db is a no-op.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS sent_messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      client_request_id TEXT UNIQUE NOT NULL,
      connection_id TEXT,
      from_addr TEXT NOT NULL,
      to_json TEXT NOT NULL,
      cc_json TEXT NOT NULL DEFAULT '[]',
      recipients_json TEXT NOT NULL,
      subject TEXT,
      message_id TEXT,
      status TEXT NOT NULL DEFAULT 'sent' CHECK (status IN ('sent','failed')),
      smtp_response TEXT,
      error TEXT,
      sent_at INTEGER NOT NULL
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_sent_conn_day ON sent_messages(connection_id, sent_at DESC)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS sent_messages")
  end
end
