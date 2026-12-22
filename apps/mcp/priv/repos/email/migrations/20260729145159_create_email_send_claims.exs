defmodule Mcp.Repos.Email.Migrations.CreateEmailSendClaims do
  use Ecto.Migration

  # Executor-time quota and idempotency reservation. A claim is created in an
  # IMMEDIATE transaction before SMTP and removed only after a definite result is
  # recorded. It retains bounded review metadata but never the message body, so an
  # indeterminate attempt can be reconciled without replay. Additive /
  # IF NOT EXISTS per the Email repository adoption rule.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS email_send_claims (
      client_request_id TEXT PRIMARY KEY NOT NULL,
      state TEXT NOT NULL DEFAULT 'in_flight'
        CHECK (state IN ('in_flight','outcome_unknown')),
      attempt_owner BLOB NOT NULL,
      connection_id TEXT,
      from_addr TEXT NOT NULL,
      to_json TEXT NOT NULL DEFAULT '[]',
      cc_json TEXT NOT NULL DEFAULT '[]',
      recipients_json TEXT NOT NULL DEFAULT '[]',
      subject TEXT,
      message_id TEXT NOT NULL,
      claimed_at INTEGER NOT NULL
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_email_send_claims_conn_day
    ON email_send_claims (connection_id, claimed_at DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS email_send_claims")
  end
end
