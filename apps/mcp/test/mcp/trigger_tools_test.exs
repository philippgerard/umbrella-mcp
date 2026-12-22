defmodule Mcp.TriggerToolsTest do
  @moduledoc """
  Trigger tool wrappers over Mcp.Triggers: filter-string parsing on create,
  response shapes ({triggers,count} / {fires,count} / topic+action catalog),
  update/delete/fire_now passthrough, and scope/annotation declarations.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers
  alias Mcp.Approvals
  alias Mcp.Approvals.{Executor, Policy, Target}
  alias Mcp.Triggers

  @connection_id "trigger-tools-test"

  setup do
    pids =
      for repo <- [Mcp.Repos.Triggers, Mcp.Repos.Oban, Mcp.Repos.Approvals] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  defp create_trigger!(attrs \\ %{}) do
    {:ok, trigger} =
      Triggers.create(
        Map.merge(
          %{
            name: "tool-t-#{System.unique_integer([:positive])}",
            event_topic: "vault.document.classified",
            filters: ["doctype eq lab_report"],
            action: "echo",
            payload_template: "doc {{id}}"
          },
          attrs
        )
      )

    trigger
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
      "connection_id" => "trigger-target-test",
      "tool" => tool,
      "constraints" => %{"allowlist" => targets},
      "expires_at" => nil,
      "created_by" => "webauthn:test"
    })
  end

  test "trigger.create stages a canonical rule, parses filters, and writes only on execution" do
    name = "create-#{System.unique_integer([:positive])}"

    {pending, effect} =
      stage(Mcp.Tools.TriggerCreate, %{
        name: name,
        event_topic: "vault.document.classified",
        filters: ["doctype eq lab_report"],
        action: "echo",
        payload_template: "doc {{id}}"
      })

    assert pending["poll_with"] == "trigger_check_approval_status"
    refute Enum.any?(Triggers.list(), &(&1["name"] == name))
    assert effect["trigger"]["enabled"] == true
    assert effect["trigger"]["kind"] == "event"
    fingerprint = effect["trigger"]["action_fingerprint"]

    assert effect["targets"] == [
             Target.automation("trigger-name", [name]),
             Target.automation("action-binding", ["echo", "command", fingerprint])
           ]

    assert byte_size(fingerprint) == 64

    assert {:ok, t} = Executor.run(Mcp.Tools.TriggerCreate.name(), effect)
    assert t["enabled"] == true
    assert [%{"field" => "doctype", "op" => "eq", "value" => "lab_report"}] = t["filters"]

    assert {:error, msg} =
             call_tool(Mcp.Tools.TriggerCreate, %{
               name: "bad",
               event_topic: "vault.document.classified",
               filters: ["doctype-eq-lab"],
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "must be"
  end

  test "trigger.list / trigger.get shapes" do
    t = create_trigger!()

    {:ok, %{"triggers" => triggers, "count" => count}} = call_tool(Mcp.Tools.TriggerList, %{})
    assert count == length(triggers)
    assert Enum.any?(triggers, &(&1["id"] == t["id"]))

    {:ok, got} = call_tool(Mcp.Tools.TriggerGet, %{id: t["id"]})
    assert got["name"] == t["name"]
    assert {:error, _} = call_tool(Mcp.Tools.TriggerGet, %{id: 999_999})
  end

  test "trigger.update toggles enabled and replaces filters" do
    t = create_trigger!()

    {_pending, effect, updated} =
      stage_and_execute(Mcp.Tools.TriggerUpdate, %{
        id: t["id"],
        enabled: false,
        filters: ["page_count gte 2"]
      })

    assert updated["enabled"] == false
    assert [%{"field" => "page_count", "op" => "gte"}] = updated["filters"]
    assert effect["expected"]["enabled"] == true
    assert effect["desired"]["enabled"] == false
    assert hd(effect["targets"]) == Target.automation("trigger-id", [to_string(t["id"])])
  end

  test "trigger.update preserves omitted metric_args in the resolved definition" do
    t =
      create_trigger!(%{
        kind: "condition",
        event_topic: nil,
        filters: nil,
        metric: "alpaca.stock_price",
        metric_args: %{"symbol" => "INTC"},
        op: "gte",
        threshold: "10",
        poll_interval_minutes: 30,
        payload_template: "{{symbol}} {{value}}"
      })

    {_pending, effect} = stage(Mcp.Tools.TriggerUpdate, %{id: t["id"], enabled: false})

    assert effect["desired"]["metric_args"] == %{"symbol" => "INTC"}
    assert {:ok, updated} = Executor.run(Mcp.Tools.TriggerUpdate.name(), effect)
    assert updated["metric_args"] == %{"symbol" => "INTC"}
  end

  test "create, update, delete, and fire-now use typed canonical exact targets" do
    name = "target-rule-#{System.unique_integer([:positive])}"

    assert {:ok, create_effect} =
             Triggers.prepare_create_effect(%{
               name: name,
               event_topic: "vault.document.classified",
               filters: [],
               action: "echo",
               payload_template: "doc {{id}}"
             })

    assert {:ok, trigger} = Triggers.execute_create_effect(create_effect)
    assert {:ok, update_effect} = Triggers.prepare_update_effect(trigger["id"], %{enabled: false})
    assert {:ok, delete_effect} = Triggers.prepare_existing_effect(trigger["id"])
    assert {:ok, fire_effect} = Triggers.prepare_fire_now_effect(trigger["id"])

    existing_targets =
      Enum.map([update_effect, delete_effect, fire_effect], & &1["targets"])

    assert Enum.uniq(existing_targets) == [update_effect["targets"]]
    refute hd(create_effect["targets"]) == hd(update_effect["targets"])
    assert Enum.at(create_effect["targets"], 1) == Enum.at(update_effect["targets"], 1)

    assert Enum.all?(create_effect["targets"] ++ update_effect["targets"], fn target ->
             String.starts_with?(target, "mcp-automation-target:v1:") and
               String.contains?(target, ":sha256:")
           end)

    for tool <- [
          Mcp.Tools.TriggerCreate.name(),
          Mcp.Tools.TriggerUpdate.name(),
          Mcp.Tools.TriggerDelete.name(),
          Mcp.Tools.TriggerFireNow.name()
        ] do
      assert Policy.target_match(tool) == :exact
    end
  end

  test "trigger auto-policy targets do not authorize case variants" do
    create_effect = fn name ->
      assert {:ok, effect} =
               Triggers.prepare_create_effect(%{
                 name: name,
                 event_topic: "vault.document.classified",
                 filters: [],
                 action: "echo",
                 payload_template: "doc {{id}}"
               })

      effect
    end

    upper = create_effect.("Case/Rule")
    lower = create_effect.("case/rule")
    refute hd(upper["targets"]) == hd(lower["targets"])

    assert {:ok, _} = grant_targets(Mcp.Tools.TriggerCreate.name(), upper["targets"])
    assert :auto = Policy.evaluate("trigger-target-test", Mcp.Tools.TriggerCreate.name(), upper)

    assert {:fallback, :not_in_allowlist} =
             Policy.evaluate("trigger-target-test", Mcp.Tools.TriggerCreate.name(), lower)

    assert {:error, "allowlist contains an invalid target"} =
             grant_targets(
               Mcp.Tools.TriggerCreate.name(),
               Enum.map(upper["targets"], &String.upcase/1)
             )

    # The invalid replacement is rejected before it can revoke the valid grant.
    assert :auto = Policy.evaluate("trigger-target-test", Mcp.Tools.TriggerCreate.name(), upper)

    refute Target.automation("trigger-name", ["42"]) ==
             Target.automation("trigger-id", ["42"])
  end

  test "trigger.fire_now test-fires and trigger.history reports it" do
    t = create_trigger!()

    {pending, effect} = stage(Mcp.Tools.TriggerFireNow, %{id: t["id"]})
    assert effect["fire"]["rendered"] == "doc test"
    assert Triggers.history(t["id"]) == []

    assert {:ok, %{"status" => "ok"}} =
             Executor.run(Mcp.Tools.TriggerFireNow.name(), effect)

    assert {:ok, %{"status" => "pending"}} =
             call_tool(
               Mcp.Tools.TriggerCheckApprovalStatus,
               %{request_id: pending["request_id"]},
               frame([], @connection_id)
             )

    {:ok, %{"fires" => [fire], "count" => 1}} =
      call_tool(Mcp.Tools.TriggerHistory, %{id: t["id"]})

    assert fire["test"] == true
    assert {:error, _} = call_tool(Mcp.Tools.TriggerHistory, %{id: 999_999})
  end

  test "trigger.delete removes the rule" do
    t = create_trigger!()

    {_pending, _effect, %{"deleted" => true}} =
      stage_and_execute(Mcp.Tools.TriggerDelete, %{id: t["id"]})

    assert {:error, _} = call_tool(Mcp.Tools.TriggerGet, %{id: t["id"]})
  end

  test "trigger.list_topics returns the catalog plus available actions" do
    {:ok, %{"topics" => topics, "actions" => actions}} =
      call_tool(Mcp.Tools.TriggerListTopics, %{})

    assert Enum.any?(topics, &(&1["topic"] == "vault.document.classified"))
    assert Enum.all?(topics, &(is_list(&1["fields"]) and &1["fields"] != []))
    assert Enum.any?(actions, &(&1["name"] == "notify"))
  end

  test "trigger.list_metrics returns the metric catalog with args and ops" do
    {:ok, %{"metrics" => metrics, "count" => count, "ops" => ops}} =
      call_tool(Mcp.Tools.TriggerListMetrics, %{})

    assert count == length(metrics) and count > 0
    assert "lte" in ops

    alpaca = Enum.find(metrics, &(&1["metric"] == "alpaca.stock_price"))
    assert alpaca["cost"] == "remote"
    assert [%{"name" => "symbol", "required" => true}] = alpaca["args"]
  end

  test "every trigger tool declares scopes and derives sane annotations" do
    for mod <- [
          Mcp.Tools.TriggerList,
          Mcp.Tools.TriggerGet,
          Mcp.Tools.TriggerCreate,
          Mcp.Tools.TriggerUpdate,
          Mcp.Tools.TriggerDelete,
          Mcp.Tools.TriggerFireNow,
          Mcp.Tools.TriggerCheckApprovalStatus,
          Mcp.Tools.TriggerHistory,
          Mcp.Tools.TriggerListTopics,
          Mcp.Tools.TriggerListMetrics
        ] do
      assert mod.__scopes__() not in [nil, []]
      assert String.starts_with?(mod.name(), "trigger.")
    end

    assert Mcp.Tools.TriggerList.annotations()["readOnlyHint"] == true
    assert Mcp.Tools.TriggerDelete.annotations()["destructiveHint"] == true
  end

  test "definition and action-registry drift fail closed" do
    t = create_trigger!()
    {_pending, update_effect} = stage(Mcp.Tools.TriggerUpdate, %{id: t["id"], enabled: false})

    assert {:ok, _} = Triggers.update(t["id"], %{payload_template: "changed {{id}}"})
    assert {:error, :drift} = Executor.run(Mcp.Tools.TriggerUpdate.name(), update_effect)

    original = Application.fetch_env!(:mcp, :cron_actions_json)
    on_exit(fn -> Application.put_env(:mcp, :cron_actions_json, original) end)
    {_pending, fire_effect} = stage(Mcp.Tools.TriggerFireNow, %{id: t["id"]})

    Application.put_env(
      :mcp,
      :cron_actions_json,
      ~s([{"name":"echo","type":"command","command":["/bin/printf","{{payload}}"]}])
    )

    assert {:error, :drift} = Executor.run(Mcp.Tools.TriggerFireNow.name(), fire_effect)
  end

  test "standing trigger authority disables rather than following a remapped action" do
    original = Application.fetch_env!(:mcp, :cron_actions_json)
    on_exit(fn -> Application.put_env(:mcp, :cron_actions_json, original) end)
    t = create_trigger!(%{filters: []})
    revoke = create_trigger!(%{filters: []})

    Application.put_env(
      :mcp,
      :cron_actions_json,
      ~s([{"name":"echo","type":"command","command":["/bin/printf","{{payload}}"]}])
    )

    {_pending, _effect, disabled} =
      stage_and_execute(Mcp.Tools.TriggerUpdate, %{id: revoke["id"], enabled: false})

    assert disabled["enabled"] == false

    assert {:ok, %{"status" => "error", "detail" => detail}} =
             Triggers.execute_fire(
               t["id"],
               %{"id" => "1", "doctype" => "lab_report", "page_count" => "1"},
               "1"
             )

    assert detail =~ "Action binding changed"
    assert {:ok, fresh} = Triggers.get(t["id"])
    assert fresh["enabled"] == false
  end

  test "status polling rejects request ids from another sensitive family" do
    t = create_trigger!()
    {pending, effect} = stage(Mcp.Tools.TriggerDelete, %{id: t["id"]})

    assert {:ok, %{"tool" => "trigger.delete", "status" => "pending"}} =
             call_tool(
               Mcp.Tools.TriggerCheckApprovalStatus,
               %{request_id: pending["request_id"]},
               frame([], @connection_id)
             )

    {:ok, foreign} =
      Approvals.stage("cron.schedule_delete", %{"job_id" => 1}, connection_id: @connection_id)

    assert {:error, msg} =
             call_tool(
               Mcp.Tools.TriggerCheckApprovalStatus,
               %{request_id: foreign.id},
               frame([], @connection_id)
             )

    assert msg =~ "No such trigger request_id"
    assert Mcp.Tools.TriggerDelete.policy().target_fn.(effect) == effect["targets"]
    assert Mcp.Tools.TriggerDelete.policy().target_match == :exact
    assert length(effect["targets"]) == 2
  end
end
