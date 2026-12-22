defmodule Mcp.Parqet.KeepaliveWorker do
  @moduledoc """
  Proactively refresh the Parqet Connect token to keep the refresh token warm
  against any inactivity-based expiry, and to surface a dead connection early
  (recorded in parqet_token_health, read back via parqet.status). Oban cron,
  self-gating: a no-op unless a client_id is configured. `keep_alive/0` itself
  no-ops when never connected. Mirrors the earlier server's keep-alive timer.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 900, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias Mcp.Parqet.Oauth

  @impl Oban.Worker
  def perform(_job) do
    if Oauth.configured?(), do: Oauth.keep_alive()
    :ok
  end
end
