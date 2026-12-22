defmodule Mcp.Triggers.FireJob do
  @moduledoc """
  One trigger firing as a durable Oban job — enqueued by `Mcp.Triggers.emit/2`
  so an event that matched survives a deploy/restart between emit and action.
  `max_attempts: 1` like cron's RunJob: action outcomes (including failures)
  are DOMAIN-recorded in `trigger_fires`, never Oban-retried — a prompt action
  must not wake the agent twice for one event. Uniqueness on
  (trigger_id, subject) dedups a double-emit racing through the queue; the
  period outlasts the longest action timeout (300s agent wake), the same
  budget reasoning as cron.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [
      period: 660,
      keys: [:trigger_id, :subject],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"trigger_id" => _id, "expected" => _expected, "fire" => _fire} = effect
      }) do
    case Mcp.Triggers.execute_queued_fire_effect(effect) do
      {:ok, _} -> :ok
      {:retry, seconds} -> {:snooze, seconds}
      {:error, reason} -> {:discard, "bound trigger fire skipped: #{inspect(reason)}"}
    end
  end

  # Jobs emitted by code predating content-bound automation do not carry the
  # approved rule definition. The action-binding migration disables their source
  # rows, and the worker additionally fails closed rather than resolving them
  # against whatever definition happens to use that id after the deploy.
  def perform(%Oban.Job{}), do: {:discard, "unbound legacy trigger fire skipped"}
end
