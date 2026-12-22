defmodule Mcp.SyncFailures.PruneWorker do
  @moduledoc """
  Daily physical retention sweep for the bounded sync diagnostics ledger.

  Read paths independently hide expired rows; this worker ensures quiet sources
  do not leave rows older than 30 days in the database indefinitely.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 86_400, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  @impl Oban.Worker
  def perform(_job) do
    case Mcp.SyncFailures.prune_expired() do
      {:ok, _count} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
