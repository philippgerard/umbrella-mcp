defmodule Mcp.CronToolsTest do
  @moduledoc "Tool-wrapper (execute/2) coverage for the cron tools."
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers
  alias Mcp.Approvals
  alias Mcp.Approvals.{Executor, Policy, Target}
  alias Mcp.Cron

  alias Mcp.Tools.{
    CronCheckApprovalStatus,
    CronListActions,
    CronScheduleCreate,
    CronScheduleDelete,
    CronScheduleGet,
    CronScheduleList,
    CronScheduleRunNow,
    CronScheduleUpdate
  }

  @connection_id "cron-tools-test"

  setup do
    pids =
      for repo <- [Mcp.Repos.Cron, Mcp.Repos.Approvals, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  defp echo_job(agent, name, sched) do
    {:ok, _} =
      Cron.create_job(Map.merge(%{"agent" => agent, "name" => name, "action" => "echo"}, sched))
  end

  defp stage(mod, params) do
    assert {:ok, %{"status" => "pending_approval"} = pending} =
             call_tool(mod, params, frame([], @connection_id))

    row = Approvals.get(pending["request_id"])
    assert row.tool == mod.name()
    {pending, Approvals.resolved_payload(row)}
  end

  defp stage_and_execute(mod, params) do
    {pending, effect} = stage(mod, params)
    assert {:ok, result} = Executor.run(mod.name(), effect)
    {pending, effect, result}
  end

  defp grant_targets(tool, targets) do
    Policy.create(%{
      "connection_id" => "cron-target-test",
      "tool" => tool,
      "constraints" => %{"allowlist" => targets},
      "expires_at" => nil,
      "created_by" => "webauthn:test"
    })
  end

  describe "list_actions" do
    test "returns the operator allowlist" do
      assert {:ok, %{"actions" => actions}} = call_tool(CronListActions, %{})
      assert Enum.any?(actions, &(&1["name"] == "echo"))
    end
  end

  describe "schedule_create" do
    test "creates a recurring job and persists it" do
      params = %{
        agent: "lethe",
        name: "brief",
        action: "echo",
        payload: "gm",
        cron: "30 7 * * *",
        timezone: "Europe/Berlin"
      }

      {_pending, effect, job} = stage_and_execute(CronScheduleCreate, params)

      assert job["name"] == "brief"
      assert job["schedule"]["kind"] == "cron"
      assert job["enabled"] == true
      assert is_binary(job["next_run_at"])
      assert Cron.get_job("lethe", "brief")["action"] == "echo"
      fingerprint = effect["job"]["action_fingerprint"]

      assert effect["targets"] == [
               Target.automation("cron-schedule", ["lethe", "brief"]),
               Target.automation("action-binding", ["echo", "command", fingerprint])
             ]

      assert byte_size(fingerprint) == 64
    end

    test "stages a canonical one-shot without writing before approval execution" do
      {pending, effect} =
        stage(CronScheduleCreate, %{
          agent: "lethe",
          name: "once",
          action: "echo",
          run_at: "2099-01-01T00:00:00Z"
        })

      assert pending["poll_with"] == "cron_check_approval_status"
      assert Cron.get_job("lethe", "once") == nil
      assert effect["job"]["schedule_kind"] == "once"
      assert effect["job"]["timezone"] == "UTC"

      assert {:ok, job} = Executor.run(CronScheduleCreate.name(), effect)

      assert job["schedule"]["kind"] == "once"
      assert job["schedule"]["run_at"] == "2099-01-01T00:00:00Z"
      assert Cron.get_job("lethe", "once")["schedule_kind"] == "once"
    end

    test "rejects a non-allowlisted action" do
      assert {:error, msg} =
               call_tool(CronScheduleCreate, %{
                 agent: "lethe",
                 name: "evil",
                 action: "rm-rf",
                 cron: "0 0 * * *"
               })

      assert msg =~ "Unknown action"
      assert Cron.get_job("lethe", "evil") == nil
    end

    test "rejects an invalid cron expression" do
      assert {:error, _msg} =
               call_tool(CronScheduleCreate, %{
                 agent: "lethe",
                 name: "bad",
                 action: "echo",
                 cron: "99 7 * * *"
               })

      assert Cron.get_job("lethe", "bad") == nil
    end
  end

  describe "schedule_list" do
    test "returns jobs, filterable by agent" do
      echo_job("a", "one", %{"cron" => "0 0 * * *"})
      echo_job("b", "two", %{"cron" => "0 0 * * *"})

      assert {:ok, %{"jobs" => all}} = call_tool(CronScheduleList, %{})
      assert length(all) == 2

      assert {:ok, %{"jobs" => [job]}} = call_tool(CronScheduleList, %{agent: "a"})
      assert job["name"] == "one"
    end
  end

  describe "schedule_get" do
    test "returns the job with run history" do
      echo_job("g", "j", %{"cron" => "0 0 * * *"})

      assert {:ok, job} = call_tool(CronScheduleGet, %{agent: "g", name: "j"})
      assert job["name"] == "j"
      assert job["recent_runs"] == []
    end

    test "on an unknown job returns an error" do
      assert {:error, msg} = call_tool(CronScheduleGet, %{agent: "g", name: "missing"})
      assert msg =~ "No job"
    end
  end

  describe "schedule_update" do
    test "changes fields and recomputes the schedule" do
      echo_job("u", "j", %{"cron" => "0 0 * * *"})

      {_pending, effect, job} =
        stage_and_execute(CronScheduleUpdate, %{
          agent: "u",
          name: "j",
          run_at: "2099-01-01T00:00:00Z"
        })

      assert job["schedule"]["kind"] == "once"
      assert job["next_run_at"] == "2099-01-01T00:00:00Z"
      assert Cron.get_job("u", "j")["schedule_kind"] == "once"
      assert effect["expected"]["schedule_kind"] == "cron"
      assert effect["desired"]["schedule_kind"] == "once"
    end

    test "rejects a non-allowlisted action" do
      echo_job("u", "k", %{"cron" => "0 0 * * *"})

      assert {:error, msg} =
               call_tool(CronScheduleUpdate, %{agent: "u", name: "k", action: "nope"})

      assert msg =~ "Unknown action"
    end

    test "on an unknown job returns an error" do
      assert {:error, msg} =
               call_tool(CronScheduleUpdate, %{agent: "u", name: "missing", payload: "x"})

      assert msg =~ "No job"
    end
  end

  describe "schedule_delete" do
    test "removes the job" do
      echo_job("d", "j", %{"cron" => "0 0 * * *"})

      {_pending, _effect, res} =
        stage_and_execute(CronScheduleDelete, %{agent: "d", name: "j"})

      assert res["deleted"] == true
      assert Cron.get_job("d", "j") == nil
    end

    test "on an unknown job returns an error" do
      assert {:error, msg} = call_tool(CronScheduleDelete, %{agent: "d", name: "missing"})
      assert msg =~ "No job"
    end
  end

  describe "schedule_run_now" do
    test "fires the action and records the run" do
      echo_job("rn", "once", %{"run_at" => "2099-01-01T00:00:00Z"})

      {_pending, effect, res} =
        stage_and_execute(CronScheduleRunNow, %{agent: "rn", name: "once"})

      assert res["queued"] == true
      assert Cron.get_job("rn", "once")["run_count"] == 0

      assert :ok =
               Mcp.Cron.RunJob.perform(%Oban.Job{
                 args: Map.take(effect, ["job_id", "expected"])
               })

      fresh = Cron.get_job("rn", "once")
      assert fresh["run_count"] == 1
      assert [%{"status" => "ok"}] = Cron.recent_runs(fresh["id"])
    end

    test "on an unknown job returns an error" do
      assert {:error, msg} = call_tool(CronScheduleRunNow, %{agent: "rn", name: "missing"})
      assert msg =~ "No job"
    end

    test "queued approval revalidates definition drift immediately before firing" do
      echo_job("rn", "drift", %{"cron" => "0 0 * * *", "payload" => "approved"})

      {_pending, effect, %{"queued" => true}} =
        stage_and_execute(CronScheduleRunNow, %{agent: "rn", name: "drift"})

      assert {:ok, _} = Cron.update_job("rn", "drift", %{"payload" => "changed"})

      assert {:discard, detail} =
               Mcp.Cron.RunJob.perform(%Oban.Job{
                 args: Map.take(effect, ["job_id", "expected"])
               })

      assert detail =~ "drift"
      assert Cron.get_job("rn", "drift")["run_count"] == 0
    end
  end

  test "definition drift prevents an approved update" do
    echo_job("drift", "job", %{"cron" => "0 0 * * *"})

    {_pending, effect} =
      stage(CronScheduleUpdate, %{agent: "drift", name: "job", payload: "approved"})

    assert {:ok, _} = Cron.update_job("drift", "job", %{"payload" => "changed"})
    assert {:error, :drift} = Executor.run(CronScheduleUpdate.name(), effect)
    assert Cron.get_job("drift", "job")["payload"] == "changed"
  end

  test "create, update, delete, and run-now use the same canonical exact targets" do
    attrs = %{
      "agent" => "target-owner",
      "name" => "target-job",
      "action" => "echo",
      "payload" => "before",
      "cron" => "0 0 * * *"
    }

    assert {:ok, create_effect} = Cron.prepare_create_effect(attrs)
    assert {:ok, _job} = Cron.execute_create_effect(create_effect)

    assert {:ok, update_effect} =
             Cron.prepare_update_effect("target-owner", "target-job", %{"payload" => "after"})

    assert {:ok, delete_effect} = Cron.prepare_existing_effect("target-owner", "target-job")
    assert {:ok, run_effect} = Cron.prepare_run_now_effect("target-owner", "target-job")

    assert Enum.uniq(
             Enum.map(
               [create_effect, update_effect, delete_effect, run_effect],
               & &1["targets"]
             )
           ) == [create_effect["targets"]]

    assert Enum.all?(create_effect["targets"], fn target ->
             String.starts_with?(target, "mcp-automation-target:v1:") and
               String.contains?(target, ":sha256:")
           end)

    for tool <- [
          CronScheduleCreate.name(),
          CronScheduleUpdate.name(),
          CronScheduleDelete.name(),
          CronScheduleRunNow.name()
        ] do
      assert Policy.target_match(tool) == :exact
    end
  end

  test "auto-policy targets do not case-fold or collide across slash-delimited fields" do
    create_effect = fn agent, name ->
      assert {:ok, effect} =
               Cron.prepare_create_effect(%{
                 "agent" => agent,
                 "name" => name,
                 "action" => "echo",
                 "cron" => "0 0 * * *"
               })

      effect
    end

    slash_left = create_effect.("a/b", "c")
    slash_right = create_effect.("a", "b/c")
    refute hd(slash_left["targets"]) == hd(slash_right["targets"])

    assert {:ok, _} = grant_targets(CronScheduleCreate.name(), slash_left["targets"])
    assert :auto = Policy.evaluate("cron-target-test", CronScheduleCreate.name(), slash_left)

    assert {:fallback, :not_in_allowlist} =
             Policy.evaluate("cron-target-test", CronScheduleCreate.name(), slash_right)

    assert {:ok, _} =
             Policy.create(%{
               "connection_id" => "cron-target-test",
               "tool" => CronScheduleCreate.name(),
               "constraints" => %{"denylist" => [hd(slash_left["targets"])]},
               "expires_at" => nil,
               "created_by" => "webauthn:test"
             })

    assert {:fallback, :in_denylist} =
             Policy.evaluate("cron-target-test", CronScheduleCreate.name(), slash_left)

    assert :auto =
             Policy.evaluate("cron-target-test", CronScheduleCreate.name(), slash_right)

    upper = create_effect.("CaseOwner", "Daily")
    lower = create_effect.("caseowner", "Daily")
    refute hd(upper["targets"]) == hd(lower["targets"])

    assert {:ok, _} = grant_targets(CronScheduleCreate.name(), upper["targets"])
    assert :auto = Policy.evaluate("cron-target-test", CronScheduleCreate.name(), upper)

    assert {:fallback, :not_in_allowlist} =
             Policy.evaluate("cron-target-test", CronScheduleCreate.name(), lower)

    assert {:error, "allowlist contains an invalid target"} =
             grant_targets(
               CronScheduleCreate.name(),
               Enum.map(upper["targets"], &String.upcase/1)
             )

    # The invalid replacement is rejected before it can revoke the valid grant.
    assert :auto = Policy.evaluate("cron-target-test", CronScheduleCreate.name(), upper)

    assert {:error, "denylist contains an invalid target"} =
             Policy.create(%{
               "connection_id" => "cron-target-test",
               "tool" => CronScheduleCreate.name(),
               "constraints" => %{"denylist" => ["schedule:a/b/c"]},
               "expires_at" => nil,
               "created_by" => "webauthn:test"
             })

    assert {:fallback, :not_in_allowlist} =
             Policy.evaluate("cron-target-test", CronScheduleCreate.name(), slash_right)
  end

  test "action remapping prevents approval execution and disables future standing authority" do
    original = Application.fetch_env!(:mcp, :cron_actions_json)

    on_exit(fn -> Application.put_env(:mcp, :cron_actions_json, original) end)

    {_pending, create_effect} =
      stage(CronScheduleCreate, %{
        agent: "binding",
        name: "job",
        action: "echo",
        payload: "safe",
        cron: "0 0 * * *"
      })

    Application.put_env(
      :mcp,
      :cron_actions_json,
      ~s([{"name":"echo","type":"command","command":["/bin/printf","{{payload}}"]}])
    )

    assert {:error, :drift} = Executor.run(CronScheduleCreate.name(), create_effect)
    assert Cron.get_job("binding", "job") == nil

    Application.put_env(:mcp, :cron_actions_json, original)
    echo_job("binding", "standing", %{"cron" => "0 0 * * *", "payload" => "safe"})
    echo_job("binding", "revoke", %{"cron" => "0 0 * * *", "payload" => "safe"})
    job = Cron.get_job("binding", "standing")

    Application.put_env(
      :mcp,
      :cron_actions_json,
      ~s([{"name":"echo","type":"command","command":["/bin/printf","{{payload}}"]}])
    )

    {_pending, _effect, disabled} =
      stage_and_execute(CronScheduleUpdate, %{
        agent: "binding",
        name: "revoke",
        enabled: false
      })

    assert disabled["enabled"] == false

    assert :ok = Cron.fire(job)
    fresh = Cron.get_job("binding", "standing")
    assert fresh["enabled"] == 0
    assert fresh["last_status"] == "error"
    assert fresh["last_detail"] =~ "action binding changed"
  end

  test "status polling is family-scoped and policies bind identity plus action" do
    {pending, effect} =
      stage(CronScheduleCreate, %{
        agent: "status",
        name: "job",
        action: "echo",
        cron: "0 0 * * *"
      })

    assert {:ok, %{"status" => "pending", "tool" => "cron.schedule_create"}} =
             call_tool(
               CronCheckApprovalStatus,
               %{request_id: pending["request_id"]},
               frame([], @connection_id)
             )

    {:ok, foreign} =
      Approvals.stage("trigger.delete", %{"trigger_id" => 1}, connection_id: @connection_id)

    assert {:error, msg} =
             call_tool(
               CronCheckApprovalStatus,
               %{request_id: foreign.id},
               frame([], @connection_id)
             )

    assert msg =~ "No such cron request_id"
    assert CronScheduleCreate.policy().target_fn.(effect) == effect["targets"]
    assert CronScheduleCreate.policy().target_match == :exact
    assert length(effect["targets"]) == 2
  end
end
