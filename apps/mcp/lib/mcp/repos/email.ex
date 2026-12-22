defmodule Mcp.Repos.Email do
  @moduledoc """
  SQLite repo for the Email context (email.db). Greenfield — no data to migrate
  (§10.7); holds the completed send ledger (`sent_messages`) plus durable
  executor-time claims (`email_send_claims`) used for SMTP idempotency and
  atomic per-connection daily-cap admission. The completed ledger remains a
  queryable audit of every transmit beyond the approval chain.
  """
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
