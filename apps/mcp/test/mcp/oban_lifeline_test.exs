defmodule Mcp.ObanLifelineTest do
  @moduledoc """
  Orphan rescue on the SQLite (Lite) engine.

  A node that stops mid-run leaves its job in `executing` forever. That is not
  cosmetic here: a serial queue keeps its only slot occupied, and a worker whose
  uniqueness covers `executing` then rejects every later insert as a duplicate,
  so one restart can wedge a recurring job permanently while the scheduler keeps
  running everything else.

  `Oban.Engines.Lite` does not implement `rescue_jobs/3`, so Oban falls back to
  `Oban.Engines.Basic` — code its own comment describes as written for Postgres.
  The fallback issues `update_all` with a `select`, which needs RETURNING. These
  tests assert the rescue genuinely works against SQLite rather than assuming
  the fallback is portable.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Mcp.Repos.Oban, as: Repo

  # Read from config rather than restated, so the tests below exercise the window
  # this installation actually runs with.
  @rescue_after :mcp
                |> Application.compile_env(Oban)
                |> Keyword.fetch!(:plugins)
                |> Enum.find_value(fn
                  {Oban.Plugins.Lifeline, opts} -> Keyword.fetch!(opts, :rescue_after)
                  _ -> nil
                end)

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "Lifeline is configured, so an orphaned job cannot wedge a queue forever" do
    plugins =
      :mcp
      |> Application.get_env(Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.map(fn
        {module, _opts} -> module
        module -> module
      end)

    assert Oban.Plugins.Lifeline in plugins
  end

  test "the rescue window stays longer than the longest job a worker may legitimately run" do
    # The window is a correctness boundary. Lifeline cannot tell a dead node from
    # a slow job, so anything still running when the window elapses is made
    # available again and may execute a SECOND time — for a Cron command or
    # webhook action that means running an external effect twice. The longest
    # bounded runtime here is a Cron action, which is why its operator-supplied
    # timeout is clamped at all. Shortening the window below that ceiling is the
    # mistake this test exists to catch.
    assert @rescue_after > Mcp.Cron.Actions.max_action_timeout()
  end

  test "an orphaned executing job is returned to available on the Lite engine" do
    stalled = insert_executing!("stalled", attempt: 1, ms_ago: @rescue_after * 2)
    running = insert_executing!("running", attempt: 1, ms_ago: div(@rescue_after, 2))

    assert {:ok, rescued} = rescue_jobs()

    assert stalled.id in Enum.map(rescued, & &1.id)
    assert state_of(stalled.id) == "available"

    # Still inside the window: a job that is merely slow is never rescued out
    # from under the node that is actively running it.
    refute running.id in Enum.map(rescued, & &1.id)
    assert state_of(running.id) == "executing"
  end

  test "an orphan that has exhausted its attempts is discarded rather than looped" do
    exhausted = insert_executing!("exhausted", attempt: 5, ms_ago: @rescue_after * 2)

    assert {:ok, _rescued} = rescue_jobs()

    # Documented, not endorsed. Discarding skips the worker's own terminal
    # failure path, so a one-shot worker that marked a domain row in-progress
    # before crashing keeps that row un-finalized. That gap is not introduced
    # here: without Lifeline the same row is stuck AND the job stays `executing`
    # forever, which is strictly worse. Terminalizing such rows needs a
    # per-worker reconciler and is tracked separately.
    assert state_of(exhausted.id) == "discarded"
  end

  defp rescue_jobs do
    # Built directly rather than fetched from a running instance: the suite runs
    # Oban in :manual testing mode, and the point here is the engine's SQL, not
    # the supervision tree.
    conf =
      Oban.Config.new(
        name: __MODULE__.Oban,
        repo: Repo,
        engine: Oban.Engines.Lite,
        notifier: Oban.Notifiers.PG
      )

    Oban.Engine.rescue_jobs(conf, Oban.Job, rescue_after: @rescue_after)
  end

  defp insert_executing!(suffix, attempt: attempt, ms_ago: ms_ago) do
    attempted_at = DateTime.add(DateTime.utc_now(), -ms_ago, :millisecond)

    %{}
    |> Oban.Job.new(worker: "Mcp.ObanLifelineTest.Worker.#{suffix}", queue: :health_projection)
    |> Ecto.Changeset.change(
      state: "executing",
      attempt: attempt,
      max_attempts: 5,
      attempted_at: attempted_at
    )
    |> Repo.insert!()
  end

  defp state_of(id) do
    Repo.one!(from j in Oban.Job, where: j.id == ^id, select: j.state)
  end
end
