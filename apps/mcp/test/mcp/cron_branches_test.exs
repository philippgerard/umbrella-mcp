defmodule Mcp.CronBranchesTest do
  @moduledoc "Branch coverage for the cron registry and the action allowlist (error + edge paths)."
  use ExUnit.Case, async: false

  alias Mcp.Repos.Cron, as: Repo
  alias Mcp.Cron
  alias Mcp.Cron.Actions

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  describe "create/update validation" do
    test "create_job rejects an invalid cron expression" do
      assert {:error, _} =
               Cron.create_job(%{
                 "agent" => "a",
                 "name" => "x",
                 "action" => "echo",
                 "cron" => "99 7 * * *"
               })
    end

    test "create_job rejects an invalid timezone" do
      assert {:error, m} =
               Cron.create_job(%{
                 "agent" => "a",
                 "name" => "x",
                 "action" => "echo",
                 "cron" => "0 0 * * *",
                 "timezone" => "Mars/Phobos"
               })

      assert m =~ "Invalid IANA timezone"
    end

    test "create_job rejects a malformed run_at and a bad-tz run_at" do
      assert {:error, m} =
               Cron.create_job(%{
                 "agent" => "a",
                 "name" => "x",
                 "action" => "echo",
                 "run_at" => "not-a-date"
               })

      assert m =~ "Invalid run_at"

      assert {:error, m2} =
               Cron.create_job(%{
                 "agent" => "a",
                 "name" => "y",
                 "action" => "echo",
                 "run_at" => "2099-01-01T00:00:00Z",
                 "timezone" => "Mars/Phobos"
               })

      assert m2 =~ "Invalid IANA timezone"
    end

    test "update_job on an unknown job errors" do
      assert {:error, m} = Cron.update_job("none", "none", %{"payload" => "x"})
      assert m =~ "No job"
    end

    test "update_job rejects cron+run_at together, a bad action, and a bad timezone" do
      echo("u", "j", %{"cron" => "0 0 * * *"})

      assert {:error, m1} =
               Cron.update_job("u", "j", %{
                 "cron" => "0 0 * * *",
                 "run_at" => "2099-01-01T00:00:00Z"
               })

      assert m1 =~ "only one of"

      assert {:error, m2} = Cron.update_job("u", "j", %{"action" => "nope"})
      assert m2 =~ "Unknown action"

      assert {:error, m3} = Cron.update_job("u", "j", %{"timezone" => "Mars/Phobos"})
      assert m3 =~ "Invalid IANA timezone"
    end

    test "update_job rejects an invalid new cron and a past run_at" do
      echo("u", "j", %{"cron" => "0 0 * * *"})
      assert {:error, _} = Cron.update_job("u", "j", %{"cron" => "99 0 * * *"})
      assert {:error, m} = Cron.update_job("u", "j", %{"run_at" => "2000-01-01T00:00:00Z"})
      assert m =~ "future"
    end

    test "update_job changes payload, switches cron, and disabling clears next_run_at" do
      echo("u", "j", %{"cron" => "0 0 * * *"})

      assert {:ok, j1} = Cron.update_job("u", "j", %{"payload" => "new", "cron" => "15 9 * * *"})
      assert Cron.get_job("u", "j")["payload"] == "new"
      assert is_binary(j1["next_run_at"])

      assert {:ok, j2} = Cron.update_job("u", "j", %{"enabled" => false})
      assert j2["enabled"] == false
      assert j2["next_run_at"] == nil

      assert {:ok, j3} = Cron.update_job("u", "j", %{"enabled" => true})
      assert is_binary(j3["next_run_at"])
    end
  end

  describe "scheduler internals" do
    test "list_jobs can exclude disabled jobs (by agent and globally)" do
      echo("L", "on", %{"cron" => "0 0 * * *"})
      echo("L", "off", %{"cron" => "0 0 * * *"})
      {:ok, _} = Cron.update_job("L", "off", %{"enabled" => false})

      assert Cron.list_jobs("L", false) |> Enum.map(& &1["name"]) == ["on"]

      globally = Cron.list_jobs(nil, false) |> Enum.map(& &1["name"])
      assert "on" in globally
      refute "off" in globally
    end

    test "recent_runs clamps the limit" do
      echo("R", "j", %{"run_at" => "2099-01-01T00:00:00Z"})
      {:ok, _} = Cron.run_now("R", "j")
      id = Cron.get_job("R", "j")["id"]

      assert length(Cron.recent_runs(id, 1000)) <= 100
      assert Cron.recent_runs(id, -5) == []
    end

    test "fire on an unknown action records an error and disables the job" do
      echo("F", "j", %{"cron" => "0 0 * * *"})
      id = Cron.get_job("F", "j")["id"]
      Repo.query!("UPDATE jobs SET action = ? WHERE id = ?", ["ghost", id])

      assert {:ok, %{"last_status" => "error"}} = Cron.run_now("F", "j")
      fresh = Cron.get_job("F", "j")
      assert fresh["enabled"] == 0
      assert [%{"status" => "error"} | _] = Cron.recent_runs(id)
    end

    test "recompute_next returns nil for a once job whose run_at has passed" do
      echo("N", "j", %{"run_at" => "2099-01-01T00:00:00Z"})
      job = Cron.get_job("N", "j")

      assert Cron.recompute_next(Map.put(job, "run_at", "2000-01-01T00:00:00Z")) == nil
      assert Cron.get_job("N", "j")["next_run_at"] == nil
    end

    test "recompute_all disables a job with an unparseable expression" do
      echo("A", "j", %{"cron" => "*/5 * * * *"})
      id = Cron.get_job("A", "j")["id"]

      Repo.query!("UPDATE jobs SET cron_expr = ?, next_run_at = NULL WHERE id = ?", [
        "not-a-cron",
        id
      ])

      Cron.recompute_all()

      fresh = Cron.get_job("A", "j")
      assert fresh["enabled"] == 0
      assert fresh["last_status"] == "error"
      assert fresh["last_detail"] =~ "Disabled on startup"
    end
  end

  describe "Actions allowlist" do
    test "all/0 is empty when unconfigured" do
      put_actions(nil)
      assert Actions.all() == []
    end

    test "all/0 is empty for an empty config" do
      put_actions("")
      assert Actions.all() == []
    end

    test "validate!/0 passes for the configured allowlist" do
      assert Actions.validate!() == :ok
    end

    test "invalid JSON config raises" do
      put_actions("not json{")
      assert_raise ArgumentError, ~r/not valid JSON/, fn -> Actions.all() end
    end

    test "a non-array config raises" do
      put_actions(~s({"name":"x"}))
      assert_raise ArgumentError, ~r/must be a JSON array/, fn -> Actions.all() end
    end

    test "an action needs a string name" do
      put_actions(~s([{"type":"command"}]))
      assert_raise ArgumentError, ~r/needs a string/, fn -> Actions.all() end
    end

    test "an action needs a valid type" do
      put_actions(~s([{"name":"x"}]))
      assert_raise ArgumentError, ~r/invalid or missing type/, fn -> Actions.all() end
    end

    test "a command action needs a non-empty argv" do
      put_actions(~s([{"name":"c","type":"command","command":[]}]))
      assert_raise ArgumentError, ~r/non-empty/, fn -> Actions.all() end
    end

    test "a webhook action needs a url" do
      put_actions(~s([{"name":"w","type":"webhook"}]))
      assert_raise ArgumentError, ~r/url/, fn -> Actions.all() end
    end

    test "a command action embedding {{payload}} inside an argv element is rejected" do
      put_actions(
        ~s([{"name":"bad","type":"command","command":["/bin/sh","-c","echo {{payload}}"]}])
      )

      assert_raise ArgumentError, ~r/its own argv token/, fn -> Actions.all() end
    end

    test "run/2 on an unknown action returns an error" do
      assert {"error", "Unknown action: ghost"} = Actions.run("ghost", nil)
    end

    test "run/2 substitutes the payload only as a whole argv element" do
      put_actions(~s([{"name":"say","type":"command","command":["/bin/echo","{{payload}}"]}]))
      assert {"ok", "there"} = Actions.run("say", "there")
    end

    test "run/2 reports a non-zero command exit" do
      put_actions(
        ~s([{"name":"boom","type":"command","command":["/bin/sh","-c","echo oops 1>&2; exit 3"]}])
      )

      assert {"error", detail} = Actions.run("boom", nil)
      assert detail =~ "exit 3"
      assert detail =~ "oops"
    end

    test "run/2 times out a slow command" do
      put_actions(
        ~s([{"name":"slow","type":"command","command":["/bin/sleep","5"],"timeoutMs":50}])
      )

      assert {"error", detail} = Actions.run("slow", nil)
      assert detail =~ "timed out"
    end

    test "run/2 on a webhook substitutes the payload but rejects an unsupported method (no network)" do
      put_actions(
        ~s([{"name":"hook","type":"webhook","url":"http://example.test/x","method":"DELETE","body":{"k":"{{payload}}","n":[1,"{{payload}}"]}}])
      )

      assert {"error", detail} = Actions.run("hook", "val")
      assert detail =~ "Unsupported webhook method"
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp echo(agent, name, sched) do
    {:ok, j} =
      Cron.create_job(Map.merge(%{"agent" => agent, "name" => name, "action" => "echo"}, sched))

    j
  end

  defp put_actions(json) do
    prev = Application.get_env(:mcp, :cron_actions_json)
    Application.put_env(:mcp, :cron_actions_json, json)
    on_exit(fn -> Application.put_env(:mcp, :cron_actions_json, prev) end)
  end
end
