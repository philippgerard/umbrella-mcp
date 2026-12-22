defmodule Mcp.TriggersConditionsTest do
  @moduledoc """
  The condition (polled-metric) half of the triggers context: catalog-validated
  CRUD, the metric resolvers, the Tick sweep, and the edge-triggered state
  machine (fire on ok→firing, re-arm on false, refire_after_hours, cooldown,
  fetch-error handling) — driven end-to-end through the REAL local
  crm.overdue_count metric so no seam is needed.
  """
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Triggers

  setup do
    pids =
      for repo <- [Mcp.Repos.Triggers, Mcp.Repos.Oban, Mcp.Repos.Crm, Mcp.Repos.Documents] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)

  defp create_overdue_rule!(attrs \\ %{}) do
    {:ok, t} =
      Triggers.create(
        Map.merge(
          %{
            name: "cond-#{System.unique_integer([:positive])}",
            kind: "condition",
            metric: "crm.overdue_count",
            op: "gte",
            threshold: "1",
            poll_interval_minutes: 5,
            action: "echo",
            payload_template: "{{metric}} is {{value}} (threshold {{threshold}})"
          },
          attrs
        )
      )

    t
  end

  # Make crm.overdue_count return >= 1: a tracked contact with a 1-day cadence
  # whose only interaction is old.
  defp make_overdue! do
    {:ok, _} =
      Mcp.Crm.log_interaction(%{
        contact_uid: "uid-overdue",
        contact_name: "Overdue Olga",
        kind: "call",
        summary: "long ago",
        occurred_on: "2020-01-01"
      })

    {:ok, _} = Mcp.Crm.set_cadence(%{contact_uid: "uid-overdue", interval_days: 1})
  end

  defp clear_overdue!, do: {:ok, _} = Mcp.Crm.clear_cadence("uid-overdue")

  # ── CRUD validation ───────────────────────────────────────────────────────────

  test "create validates metric, args, op, threshold, poll, and template fields" do
    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "nope.metric",
               op: "lte",
               threshold: "1",
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "unknown metric"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "alpaca.stock_price",
               op: "lte",
               threshold: "500",
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "needs args: symbol"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "crm.overdue_count",
               metric_args: %{"bogus" => "1"},
               op: "lte",
               threshold: "1",
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "unknown args"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "crm.overdue_count",
               op: "contains",
               threshold: "1",
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "unknown condition op"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "crm.overdue_count",
               op: "gte",
               threshold: "  ",
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "threshold"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "crm.overdue_count",
               op: "gte",
               threshold: "1",
               poll_interval_minutes: 0,
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "poll_interval_minutes"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               metric: "crm.overdue_count",
               op: "gte",
               threshold: "1",
               action: "echo",
               payload_template: "{{doctype}}"
             })

    assert msg =~ "unknown fields: doctype"

    # a valid condition rule with metric args passes
    {:ok, t} =
      Triggers.create(%{
        name: "intc-#{System.unique_integer([:positive])}",
        kind: "condition",
        metric: "alpaca.stock_price",
        metric_args: %{"symbol" => "INTC"},
        op: "lte",
        threshold: "500",
        action: "echo",
        payload_template: "{{symbol}} at {{value}} {{unit}}"
      })

    assert t["kind"] == "condition"
    assert t["metric_args"] == %{"symbol" => "INTC"}
    assert t["state"] == "ok"
  end

  test "update re-validates, re-arms on metric change, and keeps omitted fields" do
    t = create_overdue_rule!()

    {:ok, updated} = Triggers.update(t["id"], %{threshold: "3", poll_interval_minutes: 30})
    assert updated["threshold"] == "3"
    assert updated["poll_interval_minutes"] == 30
    assert updated["metric"] == "crm.overdue_count"

    assert {:error, msg} = Triggers.update(t["id"], %{op: "contains"})
    assert msg =~ "unknown condition op"
  end

  # ── metric resolvers ──────────────────────────────────────────────────────────

  test "local metrics resolve; unconfigured remote metrics error cleanly" do
    assert {:ok, 0, %{"unit" => "contacts"}} = Triggers.Metrics.fetch("crm.overdue_count", %{})
    assert {:ok, 0, %{"unit" => "documents"}} = Triggers.Metrics.fetch("vault.failed_count", %{})

    assert {:error, msg} = Triggers.Metrics.fetch("alpaca.stock_price", %{"symbol" => "INTC"})
    assert is_binary(msg)

    assert {:error, msg} = Triggers.Metrics.fetch("health.weight_latest", %{})
    assert msg =~ "no weight" or msg =~ "raised"

    assert {:error, _} = Triggers.Metrics.fetch("no.such", %{})
  end

  # ── the edge state machine ────────────────────────────────────────────────────

  test "fires on the ok→firing edge, holds while true, re-arms on false" do
    t = create_overdue_rule!()

    # condition false: no fire, stays armed
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, after1} = Triggers.get(t["id"])
    assert after1["state"] == "ok"
    assert after1["fire_count"] == 0
    assert after1["last_value"] == "0"
    assert after1["next_poll_at"] != nil

    # condition becomes true: exactly one fire on the edge
    make_overdue!()
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, after2} = Triggers.get(t["id"])
    assert after2["state"] == "firing"
    assert after2["fire_count"] == 1
    [fire] = Triggers.history(t["id"], 5)
    assert fire["detail"] =~ "crm.overdue_count is 1"

    # still true: no re-fire without refire_after_hours
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, after3} = Triggers.get(t["id"])
    assert after3["fire_count"] == 1

    # false again: re-arms silently
    clear_overdue!()
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, after4} = Triggers.get(t["id"])
    assert after4["state"] == "ok"
    assert after4["fire_count"] == 1

    # true again: a fresh edge fires again
    {:ok, _} = Mcp.Crm.set_cadence(%{contact_uid: "uid-overdue", interval_days: 1})
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, after5} = Triggers.get(t["id"])
    assert after5["fire_count"] == 2
  end

  test "overlapping evaluations atomically claim one condition edge" do
    parent = self()

    previous =
      Map.new([:lethe_api_url, :lethe_api_token, :cron_agent_request], fn key ->
        {key, Application.get_env(:mcp, key)}
      end)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_env(key, value) end)
    end)

    Application.put_env(:mcp, :lethe_api_url, "https://agent.example.test")
    Application.put_env(:mcp, :lethe_api_token, "test-token")

    Application.put_env(:mcp, :cron_agent_request, fn _url, _headers, _body ->
      send(parent, {:condition_action_started, self()})

      receive do
        :release_condition_action -> {:ok, %{status: 200, body: "ok"}}
      end
    end)

    t = create_overdue_rule!(%{action: "prompt"})
    make_overdue!()

    first = Task.async(fn -> Triggers.evaluate_condition(t["id"]) end)
    assert_receive {:condition_action_started, first_pid}, 1_000

    second = Task.async(fn -> Triggers.evaluate_condition(t["id"]) end)
    assert :ok = Task.await(second, 1_000)
    refute_receive {:condition_action_started, _other_pid}, 50

    send(first_pid, :release_condition_action)
    assert :ok = Task.await(first, 1_000)

    assert {:ok, after_fire} = Triggers.get(t["id"])
    assert after_fire["state"] == "firing"
    assert after_fire["fire_count"] == 1
    assert [_fire] = Triggers.history(t["id"], 5)
  end

  test "EvalJob uniqueness outlasts the longest action budget" do
    unique = Mcp.Triggers.EvalJob.new(%{"trigger_id" => 1}).changes.unique

    assert unique.period >= 660
    assert :executing in unique.states
    assert :suspended in unique.states
  end

  test "refire_after_hours re-nags while the condition stays true" do
    t = create_overdue_rule!(%{refire_after_hours: 2})
    make_overdue!()

    assert :ok = Triggers.evaluate_condition(t["id"])
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, mid} = Triggers.get(t["id"])
    assert mid["fire_count"] == 1

    # age the last fire past the re-nag window
    Mcp.Repos.Triggers.query!(
      "UPDATE triggers SET last_fired_at = datetime('now', '-3 hours') WHERE id = ?",
      [t["id"]]
    )

    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, renagged} = Triggers.get(t["id"])
    assert renagged["fire_count"] == 2
  end

  test "cooldown suppresses an edge fire but still flips state" do
    t = create_overdue_rule!(%{cooldown_minutes: 60})

    # a recent prior fire puts the trigger inside its cooldown window
    Mcp.Repos.Triggers.query!(
      "UPDATE triggers SET last_fired_at = datetime('now', '-1 minute') WHERE id = ?",
      [t["id"]]
    )

    make_overdue!()
    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, after1} = Triggers.get(t["id"])
    assert after1["state"] == "firing"
    assert after1["fire_count"] == 0
  end

  test "a metric fetch error is recorded without touching the armed state" do
    {:ok, t} =
      Triggers.create(%{
        name: "err-#{System.unique_integer([:positive])}",
        kind: "condition",
        metric: "alpaca.stock_price",
        metric_args: %{"symbol" => "INTC"},
        op: "lte",
        threshold: "500",
        action: "echo",
        payload_template: ""
      })

    assert :ok = Triggers.evaluate_condition(t["id"])
    {:ok, errored} = Triggers.get(t["id"])
    assert errored["last_status"] == "error"
    assert errored["state"] == "ok"
    assert errored["fire_count"] == 0
    assert errored["next_poll_at"] != nil
  end

  # ── tick / fire_now / disabled ────────────────────────────────────────────────

  test "the tick sweep enqueues EvalJobs for due enabled rules only" do
    due = create_overdue_rule!()
    create_overdue_rule!(%{enabled: false})

    not_due = create_overdue_rule!()

    Mcp.Repos.Triggers.query!(
      "UPDATE triggers SET next_poll_at = datetime('now', '+10 minutes') WHERE id = ?",
      [not_due["id"]]
    )

    assert due["id"] in Triggers.due_condition_ids()
    refute not_due["id"] in Triggers.due_condition_ids()

    assert :ok = Mcp.Triggers.Tick.perform(%Oban.Job{})
    assert_enqueued(worker: Mcp.Triggers.EvalJob, args: %{"trigger_id" => due["id"]})
  end

  test "fire_now on a condition trigger evaluates live and records a test fire" do
    t = create_overdue_rule!(%{enabled: false})

    {:ok, %{"status" => "ok", "value" => "0"}} = Triggers.fire_now(t["id"])
    [fire] = Triggers.history(t["id"], 5)
    assert fire["test"] == true
    assert fire["detail"] =~ "crm.overdue_count is 0"

    # the armed state is untouched by a test fire
    {:ok, after_test} = Triggers.get(t["id"])
    assert after_test["state"] == "ok"
  end

  test "EvalJob performs and disabled rules are skipped" do
    t = create_overdue_rule!(%{enabled: false})
    make_overdue!()

    assert :ok = Mcp.Triggers.EvalJob.perform(%Oban.Job{args: %{"trigger_id" => t["id"]}})
    {:ok, unchanged} = Triggers.get(t["id"])
    assert unchanged["fire_count"] == 0
  end
end
