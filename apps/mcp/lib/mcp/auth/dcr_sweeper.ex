defmodule Mcp.Auth.DcrSweeper do
  @moduledoc """
  Oban cron job that prunes stale OAuth artifacts via `Mcp.Auth.sweep_stale/0`:
  expired authorization requests and codes, revoked tokens past their refresh
  window, and dynamically-registered clients that never obtained a token. RFC
  7591 DCR is unauthenticated, so without retention anyone can grow `auth.db`
  without bound. Idempotent — a no-op when nothing is stale.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    Mcp.Auth.sweep_stale()
    :ok
  end
end
