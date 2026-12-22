defmodule Mcp.Email.SendClaimBoot do
  @moduledoc """
  Synchronous boot barrier for abandoned SMTP send claims.

  A claim is `in_flight` only while an SMTP call in the current BEAM lifetime
  may still be running. After a BEAM restart every persisted attempt owner is
  dead; after an application-only restart an unlinked one-shot attempt may still
  be alive. This child checks the exact persisted owner and normalizes only
  abandoned rows after migrations and before MCP or Console reconciliation.
  """

  use GenServer

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc false
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl GenServer
  def init(_opts) do
    case Mcp.Email.UnknownSendReconciliation.recover_abandoned_in_flight(limit: :infinity) do
      {:ok, count} -> {:ok, %{recovered: count}}
      {:error, reason} -> {:stop, {:email_send_claim_recovery_failed, reason}}
    end
  end
end
