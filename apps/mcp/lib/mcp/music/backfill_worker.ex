defmodule Mcp.Music.BackfillWorker do
  @moduledoc """
  Resumable, rate-limited Last.fm history import.

  Each execution processes only a bounded number of pages. Incomplete chunks
  snooze the same durable Oban job; a retry resumes from the page checkpoint that
  was atomically committed with the preceding page.
  """

  use Oban.Worker,
    queue: :music,
    max_attempts: 20,
    unique: [
      period: 86_400,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Music.Sync

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id}) do
    if Sync.scheduled_enabled?() do
      case Sync.run_backfill_chunk(oban_job_id: job_id) do
        {:ok, %{complete?: true}} ->
          :ok

        {:ok, %{complete?: false}} ->
          {:snooze, Sync.resume_delay_seconds()}

        {:error, %{retryable: true} = error} ->
          {:snooze, Sync.retry_delay_seconds(error)}

        {:error, error} ->
          {:discard, error_message(error)}
      end
    else
      :ok
    end
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(error), do: inspect(error)
end
