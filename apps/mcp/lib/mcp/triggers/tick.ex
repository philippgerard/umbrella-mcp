defmodule Mcp.Triggers.Tick do
  @moduledoc """
  Minutely sweep for CONDITION triggers (the polled half of the triggers
  context) — the same shape as `Mcp.Cron.Tick`: scan for due rules, enqueue
  one `EvalJob` per rule so a slow metric fetch never blocks the tick. A
  trigger is due when enabled, kind `condition`, and `next_poll_at` is unset
  or in the past.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [
      period: 55,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  @impl Oban.Worker
  def perform(_job) do
    Enum.each(Mcp.Triggers.due_condition_ids(), fn id ->
      %{"trigger_id" => id}
      |> Mcp.Triggers.EvalJob.new()
      |> Oban.insert()
    end)

    :ok
  end
end
