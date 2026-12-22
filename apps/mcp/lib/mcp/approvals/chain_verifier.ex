defmodule Mcp.Approvals.ChainVerifier do
  @moduledoc """
  Daily Oban cron job that re-verifies both hash-chained audit logs (approval +
  console) end to end. Tamper-evidence only works if someone actually checks the
  chain; this is that check. A broken chain is escalated through
  `Mcp.Approvals.Notifier.notify/1` (best-effort, like every notification); an
  intact chain is logged. Read-only — never mutates either chain.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    Enum.each([:approval, :console], &check/1)
    :ok
  end

  defp check(chain) do
    case Mcp.Approvals.verify_chain(chain) do
      :ok ->
        Logger.info("audit chain verified ok: #{chain}")

      {:error, entry_id} ->
        message = "[mcp] AUDIT CHAIN BROKEN: #{chain} chain fails at entry #{entry_id}"
        Logger.error(message)
        Mcp.Approvals.Notifier.notify(message)
    end
  end
end
