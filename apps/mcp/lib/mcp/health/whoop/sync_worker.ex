defmodule Mcp.Health.Whoop.SyncWorker do
  @moduledoc """
  Scheduled Whoop sync (Oban cron, replacing the earlier server's node-cron tick). Fires
  on the crontab but self-gates: a no-op unless the adapter is enabled
  (WHOOP_ADAPTER_ENABLED), a token set exists, and no rotating-token attempt is
  quarantined for owner repair. The FIRST run after connecting (no prior
  successful sync) uses the larger backfill window; later runs use the incremental
  lookback. Retryable provider or OAuth failures use bounded Oban retry, while
  `unique` prevents a slow or retrying run from overlapping the next tick.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 900, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias Mcp.Health.OAuth
  alias Mcp.Health.Providers
  alias Mcp.Health.Whoop.Sync

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) when attempt <= 1, do: 30
  def backoff(%Oban.Job{}), do: 120

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    cfg = OAuth.config(:whoop)
    authorization_version = job_authorization_version(args)

    if cfg.enabled and Providers.connected?(:whoop) and
         not Providers.refresh_blocked?(:whoop) and
         current_authorization?(:whoop, authorization_version) do
      # A backfill run would flood per-row trigger emits with historical data —
      # suppress them; incremental runs emit (subject dedup absorbs re-upserts).
      recovery = first_sync?() or is_integer(authorization_version)
      days = if recovery, do: cfg.backfill_days || 60, else: cfg.lookback_days || 14
      runner = Application.get_env(:mcp, :whoop_sync_runner, &Sync.run/1)
      opts = [lookback_days: days, suppress_events: recovery]

      opts =
        if authorization_version,
          do: Keyword.put(opts, :authorization_version, authorization_version),
          else: opts

      case runner.(opts) do
        {:ok, %{retryable?: true}} ->
          {:error, "Whoop sync completed with retryable provider or OAuth errors"}

        {:ok, _counts} ->
          :ok

        {:error, _reason} ->
          {:error, "Whoop sync failed before completing"}
      end
    else
      :ok
    end
  end

  # No prior SUCCESSFUL whoop sync recorded ⇒ backfill on this run.
  defp first_sync? do
    Providers.sync_states("whoop") |> Enum.all?(&is_nil(&1.last_success_at))
  end

  defp job_authorization_version(%{"authorization_version" => version})
       when is_integer(version),
       do: version

  defp job_authorization_version(_args), do: nil

  defp current_authorization?(_provider, nil), do: true

  defp current_authorization?(provider, version),
    do: Providers.current_authorization?(provider, version)
end
