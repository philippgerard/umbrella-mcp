defmodule Mcp.Health.AppleHealth.SleepBackfillWorker do
  @moduledoc """
  Drains the derived-sleep backfill in bounded steps.

  One run performs several bounded steps and then stops, rather than enqueuing a
  successor. Each step is its own short write transaction, so a large stored
  history is worked through without holding a long lock and without blocking
  ingest, while the schedule provides the retry. Keeping the work inside one job
  also lets uniqueness cover every incomplete state, so a slow run can never be
  overlapped by the next tick.
  """

  use Oban.Worker,
    queue: :health_projection,
    max_attempts: 5,
    unique: [
      period: {1, :hour},
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Health.AppleHealth.SleepBackfill

  @steps_per_run 20

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Enum.at([5, 30, 120, 300], attempt - 1, 300)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    batch_size = args["batch_size"]
    steps = bounded_steps(args["steps"])

    drain(batch_size, steps)
  end

  defp drain(batch_size, steps) do
    Enum.reduce_while(1..steps, :ok, fn _step, :ok ->
      case SleepBackfill.step(batch_size: batch_size) do
        {:ok, :complete} ->
          {:halt, :ok}

        {:ok, _progress} ->
          {:cont, :ok}

        {:error, "storage_error"} ->
          {:halt, {:error, "storage_error"}}

        {:error, code} ->
          # A projector ceiling or an unusable group is not fixed by repetition;
          # it needs an operator decision and stays visible in the intake status.
          {:halt, {:cancel, "sleep_backfill_#{code}"}}
      end
    end)
  end

  defp bounded_steps(value) when is_integer(value) and value > 0 and value <= @steps_per_run,
    do: value

  defp bounded_steps(_value), do: @steps_per_run
end
