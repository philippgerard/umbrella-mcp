defmodule Mcp.Approvals.ExpirySweeper do
  @moduledoc """
  Oban cron job (§13.5.7) that TTL-expires stale `pending_actions`, including an
  auto-approved reservation abandoned before execution could claim it. Confirm
  and list already reject/hide expired pending rows lazily; this keeps the table
  tidy, safely releases orphaned auto reservations, and emits the `expired` audit
  event so abandonment is visible in the chain. Idempotent — a no-op when nothing
  is stale.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    Mcp.Approvals.sweep_expired()
    :ok
  end
end
