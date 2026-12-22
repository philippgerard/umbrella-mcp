defmodule Mcp.Email.Provider do
  @moduledoc """
  The scheduled IMAP-to-vault attachment sweep as a Data Sources adapter. The
  worker has no complete/current success ledger, so the card reports configuration
  and schedule without inventing liveness. Bounded failed runs remain available
  through the shared diagnostics history.
  """
  @behaviour Mcp.Provider

  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "email"

  @impl true
  def id, do: "vault-ingest"

  @impl true
  def source do
    mailbox = Mcp.Email.vault_ingest_mailbox()

    %{
      mcp: mcp(),
      id: id(),
      name: "Email vault ingest",
      blurb: "Scans one IMAP folder and imports document attachments into the vault.",
      source_type: :scheduled_sync,
      configured: Mcp.Email.read_configured?() and not is_nil(mailbox),
      enabled: not is_nil(mailbox),
      schedule: "every 10 min",
      direction: :inbound,
      status_tracked: false,
      account: mailbox,
      last_run_at: nil,
      last_success_at: nil,
      last_error: nil,
      manage_url: "/settings"
    }
  end
end
