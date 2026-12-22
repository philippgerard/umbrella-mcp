defmodule Mcp.CronTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Cron, as: Repo
  alias Mcp.Cron
  alias Mcp.Cron.Expr

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  describe "Expr" do
    test "parses and rejects field shapes" do
      assert %{minute: _} = Expr.parse_cron("30 7 * * *")
      assert_raise ArgumentError, fn -> Expr.parse_cron("30 7 * *") end
      assert_raise ArgumentError, fn -> Expr.parse_cron("99 7 * * *") end
      assert_raise ArgumentError, fn -> Expr.parse_cron("*/0 * * * *") end
    end

    test "next_run is timezone-aware (DST-correct)" do
      from = ~U[2026-06-01 00:00:00Z]
      assert Expr.next_run("30 7 * * *", "UTC", from) == ~U[2026-06-01 07:30:00Z]
      # 07:30 Europe/Berlin in June (CEST, UTC+2) = 05:30 UTC
      assert Expr.next_run("30 7 * * *", "Europe/Berlin", from) == ~U[2026-06-01 05:30:00Z]
    end

    test "next_run handles steps and day-of-month" do
      assert Expr.next_run("*/15 * * * *", "UTC", ~U[2026-06-01 09:02:00Z]) ==
               ~U[2026-06-01 09:15:00Z]

      assert Expr.next_run("0 0 1 * *", "UTC", ~U[2026-06-02 00:00:00Z]) ==
               ~U[2026-07-01 00:00:00Z]
    end

    test "valid_timezone?" do
      assert Expr.valid_timezone?("Europe/Berlin")
      refute Expr.valid_timezone?("Mars/Phobos")
    end
  end

  describe "registry lifecycle" do
    test "create (cron + once), list, get, update, delete" do
      assert {:ok, job} =
               Cron.create_job(%{
                 "agent" => "lethe",
                 "name" => "brief",
                 "action" => "echo",
                 "payload" => "good morning",
                 "cron" => "30 7 * * *",
                 "timezone" => "Europe/Berlin"
               })

      assert job["schedule"]["kind"] == "cron"
      assert job["enabled"] == true
      assert is_binary(job["next_run_at"])

      # duplicate (agent, name) -> friendly error
      assert {:error, msg} =
               Cron.create_job(%{
                 "agent" => "lethe",
                 "name" => "brief",
                 "action" => "echo",
                 "cron" => "0 0 * * *"
               })

      assert msg =~ "already exists"

      # unknown action rejected
      assert {:error, m2} =
               Cron.create_job(%{
                 "agent" => "lethe",
                 "name" => "x",
                 "action" => "nope",
                 "cron" => "0 0 * * *"
               })

      assert m2 =~ "Unknown action"

      # cron XOR run_at
      assert {:error, _} = Cron.create_job(%{"agent" => "a", "name" => "b", "action" => "echo"})

      assert {:error, _} =
               Cron.create_job(%{
                 "agent" => "a",
                 "name" => "b",
                 "action" => "echo",
                 "cron" => "0 0 * * *",
                 "run_at" => "2099-01-01T00:00:00Z"
               })

      # run_at must be future
      assert {:error, "run_at must be in the future"} =
               Cron.create_job(%{
                 "agent" => "a",
                 "name" => "past",
                 "action" => "echo",
                 "run_at" => "2000-01-01T00:00:00Z"
               })

      assert [_] = Cron.list_jobs("lethe")
      assert Cron.get_job("lethe", "brief")["name"] == "brief"

      # update: switch to a one-shot, recomputes next_run_at
      assert {:ok, upd} = Cron.update_job("lethe", "brief", %{"run_at" => "2099-01-01T00:00:00Z"})
      assert upd["schedule"]["kind"] == "once"
      assert upd["next_run_at"] == "2099-01-01T00:00:00Z"

      assert :ok = Cron.delete_job("lethe", "brief")
      assert {:error, _} = Cron.delete_job("lethe", "brief")
    end

    test "run_now fires the action; one-shot is disabled after firing" do
      {:ok, _} =
        Cron.create_job(%{
          "agent" => "t",
          "name" => "once",
          "action" => "echo",
          "payload" => "hi",
          "run_at" => "2099-01-01T00:00:00Z"
        })

      assert {:ok, %{"last_status" => "ok"}} = Cron.run_now("t", "once")

      fresh = Cron.get_job("t", "once")
      assert fresh["enabled"] == 0
      assert fresh["next_run_at"] == nil
      assert fresh["run_count"] == 1
      assert [%{"status" => "ok"}] = Cron.recent_runs(fresh["id"])
    end

    test "run_now on a recurring job records a run and keeps it enabled" do
      {:ok, _} =
        Cron.create_job(%{
          "agent" => "t",
          "name" => "rec",
          "action" => "echo",
          "cron" => "0 0 * * *"
        })

      assert {:ok, %{"last_status" => "ok"}} = Cron.run_now("t", "rec")
      fresh = Cron.get_job("t", "rec")
      assert fresh["enabled"] == 1
      assert is_binary(fresh["next_run_at"])
    end
  end

  describe "scheduler mechanics" do
    test "due_job_ids selects only enabled, past-due jobs" do
      {:ok, _} =
        Cron.create_job(%{
          "agent" => "s",
          "name" => "due",
          "action" => "echo",
          "cron" => "0 0 * * *"
        })

      {:ok, _} =
        Cron.create_job(%{
          "agent" => "s",
          "name" => "future",
          "action" => "echo",
          "cron" => "0 0 * * *"
        })

      due = Cron.get_job("s", "due")
      future = Cron.get_job("s", "future")

      Repo.query!("UPDATE jobs SET next_run_at = ? WHERE id = ?", [
        "2000-01-01T00:00:00Z",
        due["id"]
      ])

      Repo.query!("UPDATE jobs SET next_run_at = ? WHERE id = ?", [
        "2099-01-01T00:00:00Z",
        future["id"]
      ])

      ids = Cron.due_job_ids()
      assert due["id"] in ids
      refute future["id"] in ids
    end

    test "recompute_all advances stale runs but leaves recent misses within grace" do
      {:ok, _} =
        Cron.create_job(%{
          "agent" => "r",
          "name" => "stale",
          "action" => "echo",
          "cron" => "*/5 * * * *"
        })

      {:ok, _} =
        Cron.create_job(%{
          "agent" => "r",
          "name" => "recent",
          "action" => "echo",
          "cron" => "*/5 * * * *"
        })

      stale = Cron.get_job("r", "stale")
      recent = Cron.get_job("r", "recent")
      # stale: due 1h ago -> beyond grace -> recompute to a future slot
      Repo.query!("UPDATE jobs SET next_run_at = ? WHERE id = ?", [
        "2000-01-01T00:00:00Z",
        stale["id"]
      ])

      # recent: due a few seconds ago -> within grace -> left so the next tick fires it
      recent_due =
        DateTime.utc_now()
        |> DateTime.add(-30, :second)
        |> DateTime.truncate(:second)
        |> DateTime.to_iso8601()

      Repo.query!("UPDATE jobs SET next_run_at = ? WHERE id = ?", [recent_due, recent["id"]])

      Cron.recompute_all()

      assert Cron.get_job("r", "stale")["next_run_at"] != "2000-01-01T00:00:00Z"
      assert Cron.get_job("r", "recent")["next_run_at"] == recent_due
    end
  end
end
