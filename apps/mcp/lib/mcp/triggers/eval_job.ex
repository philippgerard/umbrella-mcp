defmodule Mcp.Triggers.EvalJob do
  @moduledoc """
  One condition-trigger evaluation: fetch the metric, compare against the
  threshold, and drive the EDGE-TRIGGERED state machine (`Mcp.Triggers.
  evaluate_condition/1`) — fire on the ok→firing transition, re-arm when the
  condition goes false, optionally re-nag while it stays true. max_attempts 1:
  a failed fetch is domain-recorded on the trigger and simply retried at the
  next poll interval, never by Oban.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [
      # A matching condition may synchronously run a command/agent action for up
      # to 300s. Keep an executing evaluation unique beyond that budget so the
      # next minutely tick cannot start a second evaluation on the same edge.
      # Completed jobs leave the listed states, so this does not delay the next
      # legitimate poll after a fast evaluation.
      period: 660,
      keys: [:trigger_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"trigger_id" => id}}) do
    Mcp.Triggers.evaluate_condition(id)
    :ok
  end
end
