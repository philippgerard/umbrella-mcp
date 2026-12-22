defmodule Mcp.Health.AppleHealth.QuantitySeriesPruneWorker do
  @moduledoc """
  Bounded retention sweep for unbound Apple quantity-series evidence.

  Staging and validated rows with no progress for the retention window are
  replayable from the companion spool and may be removed. Bound, completed,
  and tombstoned evidence is never selected.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 86_400,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Health.AppleHealth.QuantitySeries

  @impl Oban.Worker
  def perform(_job) do
    case QuantitySeries.prune_stale_staging() do
      {:ok, _count} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
