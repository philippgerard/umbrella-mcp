defmodule Mcp.Cron.Tick do
  @moduledoc """
  Oban worker run once a minute (via `Oban.Plugins.Cron`, `* * * * *`). It scans
  the jobs registry for due jobs and enqueues a `Mcp.Cron.RunJob` per job — the
  Oban replacement for the earlier server's polling loop. Slow actions never block the tick.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    ensure_recomputed_once()
    Mcp.Cron.enqueue_due()
  end

  # The earlier server recomputed next_run_at for all jobs at startup (advancing past runs
  # missed beyond the catch-up grace). We do it on the first tick after a VM
  # start (persistent_term resets per BEAM boot), before enqueueing anything.
  defp ensure_recomputed_once do
    key = {__MODULE__, :recomputed}

    unless :persistent_term.get(key, false) do
      Mcp.Cron.recompute_all()
      :persistent_term.put(key, true)
    end
  end
end
