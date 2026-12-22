defmodule Mcp.Music.SyncWorker do
  @moduledoc """
  Hourly Last.fm overlap reconciliation and backfill coordinator.

  The cron entry only needs this worker. On every enabled tick it first reconciles
  the recent overlap and durably fixes the archive boundary, then idempotently
  ensures the unique resumable backfill job exists. Its own uniqueness window
  prevents an hourly tick from overlapping a slow or retrying predecessor.
  """

  use Oban.Worker,
    queue: :music,
    max_attempts: 20,
    unique: [
      period: 3_600,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Music.{BackfillWorker, Sync}

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id}) do
    if Sync.scheduled_enabled?() and not Sync.pro_required_pause?() do
      case Sync.run_incremental(oban_job_id: job_id) do
        {:ok, _result} ->
          case ensure_backfill() do
            {:ok, _job} -> :ok
            {:error, reason} -> {:error, reason}
          end

        {:error, _error} = result ->
          worker_result(result)
      end
    else
      :ok
    end
  end

  defp ensure_backfill do
    if Sync.status().backfill.complete do
      {:ok, :already_complete}
    else
      %{} |> BackfillWorker.new() |> Oban.insert()
    end
  end

  defp worker_result({:error, %{retryable: true} = error}),
    do: {:snooze, Sync.retry_delay_seconds(error)}

  defp worker_result({:error, error}), do: {:discard, error_message(error)}

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(error), do: inspect(error)
end
