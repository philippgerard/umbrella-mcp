defmodule Mcp.Cron.RunJob do
  @moduledoc """
  Oban worker that fires ONE cron job (by id) and records the run. `unique`
  dedupes a job that is still enqueued/executing so a long action can't be fired
  twice across ticks (replaces the earlier server's in-memory in-flight set). One attempt:
  `Mcp.Cron.fire/1` records its own errors and never raises.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    # The period must outlast the longest action run, or a still-executing job
    # gets re-fired by a later tick: command and agent actions default to a 300s
    # timeout, so 120s left a double-fire window. Completed runs leave the listed
    # states, so a longer period never blocks the NEXT legitimate run.
    unique: [
      period: 660,
      keys: [:job_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"source" => "due", "job_id" => _id, "expected" => _expected} = effect
      }) do
    case Mcp.Cron.execute_queued_due_effect(effect) do
      :ok -> :ok
      {:error, reason} -> {:discard, "scheduled run skipped: #{inspect(reason)}"}
    end
  end

  def perform(%Oban.Job{args: %{"job_id" => _id, "expected" => _expected} = effect}) do
    case Mcp.Cron.execute_queued_run_now_effect(effect) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:discard, "approved run-now skipped: #{inspect(reason)}"}
    end
  end

  def perform(%Oban.Job{args: %{"job_id" => _id}}),
    do: {:discard, "scheduled run skipped: unbound definition"}
end
