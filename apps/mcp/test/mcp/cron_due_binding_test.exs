defmodule Mcp.CronDueBindingTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Cron
  alias Mcp.Cron.RunJob
  alias Mcp.Repos.Cron, as: Repo

  setup do
    pids =
      for repo <- [Mcp.Repos.Cron, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  test "a queued due run cannot fire an updated definition" do
    job = create_due_job!("stale", "approved")

    assert :ok = Cron.enqueue_due()
    assert [%Oban.Job{args: args}] = all_enqueued(worker: RunJob)
    assert args["source"] == "due"
    assert args["job_id"] == job["id"]
    assert args["expected"]["payload"] == "approved"
    assert args["expected"]["action_kind"] == job["action_kind"]
    assert args["expected"]["action_fingerprint"] == job["action_fingerprint"]

    assert {:ok, _updated} = Cron.update_job("due", "stale", %{"payload" => "changed"})

    assert {:discard, "scheduled run skipped: :drift"} =
             RunJob.perform(%Oban.Job{args: args})

    fresh = Cron.get_job("due", "stale")
    assert fresh["payload"] == "changed"
    assert fresh["run_count"] == 0
    assert Cron.recent_runs(fresh["id"]) == []
  end

  test "a queued due run fires while its bound definition is current" do
    job = create_due_job!("current", "bound")

    assert :ok = Cron.enqueue_due()
    assert [%Oban.Job{args: args}] = all_enqueued(worker: RunJob)
    assert args["expected"]["id"] == job["id"]
    assert args["expected"]["action_fingerprint"] == job["action_fingerprint"]

    assert :ok = RunJob.perform(%Oban.Job{args: args})

    fresh = Cron.get_job("due", "current")
    assert fresh["run_count"] == 1
    assert [%{"status" => "ok"}] = Cron.recent_runs(fresh["id"])
  end

  test "a legacy id-only queued run fails closed" do
    job = create_due_job!("legacy", "unbound")

    assert {:discard, "scheduled run skipped: unbound definition"} =
             RunJob.perform(%Oban.Job{args: %{"job_id" => job["id"]}})

    assert Cron.get_job("due", "legacy")["run_count"] == 0
    assert Cron.recent_runs(job["id"]) == []
  end

  defp create_due_job!(name, payload) do
    assert {:ok, _job} =
             Cron.create_job(%{
               "agent" => "due",
               "name" => name,
               "action" => "echo",
               "payload" => payload,
               "cron" => "0 0 * * *"
             })

    job = Cron.get_job("due", name)

    Repo.query!("UPDATE jobs SET next_run_at = ? WHERE id = ?", [
      "2000-01-01T00:00:00Z",
      job["id"]
    ])

    Cron.get_job("due", name)
  end
end
