defmodule Mcp.Environment.LocationBackfillWorker do
  @moduledoc """
  Drains the historical location backfill in bounded steps.

  One run reconciles a few chunks and stops rather than enqueuing a successor,
  so a decade of calendar is worked through gradually and the schedule provides
  the retry. Each step is one CalDAV fetch plus whatever geocoding that window's
  events need, so the per-run bound is deliberately small: this walks forwards
  from the configured floor over years of history, and there is no reason to do
  it quickly enough to matter to anything else.

  `unique` covers every incomplete state for an unbounded period, so a slow run
  cannot be overlapped by the next tick and the frontier cannot be advanced twice
  concurrently. The period has to outlast the cron interval to do that: a bounded
  one lets a run that overruns it look like a fresh insert six hours later, and
  two runs reading the same cursor can write it back out of order. Completed jobs
  are not in the state list, so an ordinary run never blocks the following tick.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Environment.LocationBackfill
  alias Mcp.Environment.Sync

  @steps_per_run 3

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Enum.at([30, 300], attempt - 1, 900)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    drain(bounded_steps(args["steps"]))
  end

  defp drain(steps) do
    Enum.reduce_while(1..steps, :ok, fn _step, :ok ->
      case LocationBackfill.step() do
        {:ok, :complete} -> {:halt, :ok}
        {:ok, _progress} -> {:cont, :ok}
        # A misconfigured floor is an operator decision, not something repetition
        # fixes; a transport failure is left to the bounded Oban retry.
        {:error, :invalid_backfill_floor} -> {:halt, {:cancel, "invalid_backfill_floor"}}
        {:error, reason} -> {:halt, {:error, reason_text(reason)}}
      end
    end)
  end

  # Oban keeps this string in the job's error history, which is a second store
  # and a second rendered surface. Atoms are this module's own control values and
  # carry nothing; anything else is a reason from reconciliation and goes through
  # the same allowlist as the state record, since raw ones quote calendar content
  # and provider responses.
  defp reason_text(reason) when is_atom(reason), do: to_string(reason)
  defp reason_text(reason), do: Sync.summarize_error(reason)

  defp bounded_steps(value) when is_integer(value) and value > 0 and value <= @steps_per_run,
    do: value

  defp bounded_steps(_value), do: @steps_per_run
end
