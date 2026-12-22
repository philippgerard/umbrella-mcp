defmodule Mcp.Health.Withings.SyncWorker do
  @moduledoc """
  Scheduled Withings sync (Oban cron, hourly). Self-gates on
  WITHINGS_ADAPTER_ENABLED + a stored token set; backfills on the first run; unique
  to avoid overlapping ticks. Retryable provider or OAuth failures use bounded
  Oban retry.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 3600, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias Mcp.Health.OAuth
  alias Mcp.Health.Providers
  alias Mcp.Health.Withings.Sync

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) when attempt <= 1, do: 30
  def backoff(%Oban.Job{}), do: 120

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    cfg = OAuth.config(:withings)
    authorization_version = job_authorization_version(args)

    if cfg.enabled and Providers.connected?(:withings) and
         current_authorization?(:withings, authorization_version) do
      # A backfill run would flood per-row trigger emits with historical data —
      # suppress them; incremental runs emit (subject dedup absorbs re-upserts).
      recovery = first_sync?() or is_integer(authorization_version)
      days = if recovery, do: cfg.backfill_days || 365, else: cfg.lookback_days || 30
      runner = Application.get_env(:mcp, :withings_sync_runner, &Sync.run/1)
      opts = [lookback_days: days, suppress_events: recovery]

      opts =
        if authorization_version,
          do: Keyword.put(opts, :authorization_version, authorization_version),
          else: opts

      case runner.(opts) do
        {:ok, %{retryable?: true}} ->
          {:error, "Withings sync completed with retryable provider or OAuth errors"}

        {:ok, _counts} ->
          :ok

        {:error, _reason} ->
          {:error, "Withings sync failed before completing"}
      end
    else
      :ok
    end
  end

  defp first_sync? do
    Providers.sync_states("withings") |> Enum.all?(&is_nil(&1.last_success_at))
  end

  defp job_authorization_version(%{"authorization_version" => version})
       when is_integer(version),
       do: version

  defp job_authorization_version(_args), do: nil

  defp current_authorization?(_provider, nil), do: true

  defp current_authorization?(provider, version),
    do: Providers.current_authorization?(provider, version)
end
