defmodule Mcp.Email.SentMessage do
  @moduledoc """
  One transmit attempt. `client_request_id` is the idempotency key minted when the
  send is staged (so the approved bytes carry it) — a row here means the bytes
  were already handed to SMTP, which makes the executor exactly-once across
  re-stage/retry. `recipients_json` is the resolved To+Cc union actually used as
  the SMTP envelope (Bcc is forbidden for agent sends, §10.3).
  """
  use Ecto.Schema

  schema "sent_messages" do
    field :client_request_id, :string
    field :connection_id, :string
    field :from_addr, :string
    field :to_json, :string
    field :cc_json, :string
    field :recipients_json, :string
    field :subject, :string
    field :message_id, :string
    field :status, :string
    field :smtp_response, :string
    field :error, :string
    field :sent_at, :integer
  end
end

defmodule Mcp.Email.VaultIngestedMessage do
  @moduledoc """
  One swept vault-ingest message — the idempotency log for the folder sweep
  (`Mcp.Email.sweep_vault_ingest/0`). A row means the message was scanned once
  (whatever the per-attachment outcomes); the sweep never rescans it. Keyed by
  Message-ID (UID fallback) per mailbox.
  """
  use Ecto.Schema

  schema "vault_ingested_messages" do
    field :mailbox, :string
    field :message_key, :string
    field :subject, :string
    field :from_addr, :string
    field :attachments, :integer, default: 0
    field :ingested, :integer, default: 0
    field :duplicates, :integer, default: 0
    field :skipped, :integer, default: 0
    field :errors, :string
    field :doc_ids, :string
    field :swept_at, :string, read_after_writes: true
  end
end
