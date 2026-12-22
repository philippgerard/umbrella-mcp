defmodule Mcp.TriggersReplayTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Triggers
  alias Mcp.Triggers.Replay

  @now ~U[2026-08-01 12:00:00Z]
  @event_topic "health.body.measured"

  setup do
    owners =
      for repo <- [Mcp.Repos.Triggers, Mcp.Repos.Oban, Mcp.Repos.Crm] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_emits = Application.get_env(:mcp, :trigger_emits)
    previous_request = Application.get_env(:mcp, :cron_agent_request)

    on_exit(fn ->
      restore_env(:trigger_emits, previous_emits)
      restore_env(:cron_agent_request, previous_request)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "capture_event applies the topic disclosure and subject boundary" do
    assert {:ok, event} =
             Replay.capture_event(@event_topic, %{
               source: "withings",
               source_event_id: "group-7",
               weight_kg: 80.5,
               undeclared: %{"private" => "not captured"}
             })

    assert event == %{
             topic: @event_topic,
             subject: "group-7",
             payload: %{
               "source" => "withings",
               "source_event_id" => "group-7",
               "weight_kg" => 80.5
             }
           }

    assert {:error, :unknown_topic} = Replay.capture_event("health.unknown", %{})

    assert {:error, :invalid_payload} =
             Replay.capture_event(@event_topic, %{"weight_kg" => %{"nested" => true}})
  end

  test "plan_event produces the same bounded rendered candidate as the live enqueue shape" do
    trigger = event_trigger()
    event = captured_body_event()

    assert {:ok, plan} = Replay.plan_event(trigger, event, event_evidence())

    assert plan == %{
             "kind" => "event",
             "decision" => "would_enqueue",
             "outcome" => "candidate",
             "trigger_id" => 17,
             "trigger_name" => "body-replay",
             "topic" => @event_topic,
             "subject" => "group-7",
             "action" => "echo",
             "action_kind" => "command",
             "action_fingerprint" => "fingerprint-17",
             "rendered" => "group-7 weighs 80.5 kg",
             "snapshot" => event.payload
           }

    refute Map.has_key?(plan, "expected")
    refute Map.has_key?(plan, "fire")
    assert Enum.all?(Map.keys(plan), &is_binary/1)
  end

  test "plan_event fails closed through filter, history, cooldown, and queue gates" do
    event = captured_body_event()

    cases = [
      {Map.put(event_trigger(), "enabled", false), event_evidence(), :disabled},
      {Map.put(event_trigger(), "kind", "condition"), event_evidence(), :not_event},
      {Map.put(event_trigger(), "event_topic", "health.biometric.recorded"), event_evidence(),
       :topic_mismatch},
      {Map.put(event_trigger(), "filters", [
         %{"field" => "weight_kg", "op" => "lt", "value" => "70"}
       ]), event_evidence(), :filters},
      {Map.put(event_trigger(), "once_per_subject", true), event_evidence(subject_fired?: true),
       :already_fired},
      {event_trigger(), event_evidence(queue_conflict?: true), :queue_conflict}
    ]

    for {trigger, evidence, reason} <- cases do
      assert {:ok, %{"decision" => decision, "outcome" => "skip"}} =
               Replay.plan_event(trigger, event, evidence)

      assert decision == Atom.to_string(reason)
    end

    inside =
      event_trigger()
      |> Map.put("cooldown_minutes", 60)
      |> Map.put("last_fired_at", "2026-08-01 11:00:01")

    boundary = Map.put(inside, "last_fired_at", "2026-08-01 11:00:00")

    assert {:ok, %{"decision" => "cooldown"}} =
             Replay.plan_event(inside, event, event_evidence())

    assert {:ok, %{"decision" => "would_enqueue"}} =
             Replay.plan_event(boundary, event, event_evidence())
  end

  test "plan_condition covers edge, hold, rearm, no-value, and error without fetching" do
    trigger = condition_trigger()
    result = {:ok, 80.2, %{"unit" => "kg", "date" => "2026-08-01"}}

    assert {:ok, edge} = Replay.plan_condition(trigger, result, now: @now)
    assert edge["decision"] == "edge"
    assert edge["outcome"] == "candidate"
    assert edge["next_state"] == "firing"
    assert edge["requires_edge_claim?"]
    assert edge["rendered"] == "health.weight_latest 80.2 kg on 2026-08-01"
    assert edge["snapshot"]["value"] == "80.2"
    assert edge["subject"] == "health.weight_latest"

    firing = Map.put(trigger, "state", "firing")

    assert {:ok, %{"decision" => "already_firing", "outcome" => "hold"}} =
             Replay.plan_condition(firing, result, now: @now)

    assert {:ok, rearm} =
             Replay.plan_condition(firing, {:ok, 70, %{"unit" => "kg"}}, now: @now)

    assert rearm["decision"] == "rearm"
    assert rearm["outcome"] == "transition"
    assert rearm["next_state"] == "ok"

    assert {:ok, %{"decision" => "condition_false", "outcome" => "hold", "next_state" => "ok"}} =
             Replay.plan_condition(trigger, {:ok, 70, %{"unit" => "kg"}}, now: @now)

    assert {:ok,
            %{
              "decision" => "no_value",
              "outcome" => "no_value",
              "reason" => "never synced",
              "next_state" => "ok"
            }} = Replay.plan_condition(trigger, {:no_value, "never synced"}, now: @now)

    assert {:ok,
            %{
              "decision" => "metric_error",
              "outcome" => "metric_error",
              "reason" => "provider unavailable",
              "next_state" => "ok"
            }} = Replay.plan_condition(trigger, {:error, "provider unavailable"}, now: @now)

    assert {:error, "invalid_metric_result"} =
             Replay.plan_condition(trigger, :unknown, now: @now)
  end

  test "plan_condition uses the frozen clock for cooldown and refire boundaries" do
    edge_inside =
      condition_trigger()
      |> Map.put("cooldown_minutes", 60)
      |> Map.put("last_fired_at", "2026-08-01 11:00:01")

    edge_boundary = Map.put(edge_inside, "last_fired_at", "2026-08-01 11:00:00")
    result = {:ok, 80, %{"unit" => "kg"}}

    assert {:ok,
            %{
              "decision" => "cooldown_suppressed_edge",
              "outcome" => "transition",
              "next_state" => "firing"
            }} = Replay.plan_condition(edge_inside, result, now: @now)

    assert {:ok, %{"decision" => "edge", "outcome" => "candidate"}} =
             Replay.plan_condition(edge_boundary, result, now: @now)

    refire_inside =
      condition_trigger()
      |> Map.put("state", "firing")
      |> Map.put("refire_after_hours", 2)
      |> Map.put("last_fired_at", "2026-08-01 10:00:01")

    refire_boundary = Map.put(refire_inside, "last_fired_at", "2026-08-01 10:00:00")

    assert {:ok, %{"decision" => "already_firing", "outcome" => "hold"}} =
             Replay.plan_condition(refire_inside, result, now: @now)

    assert {:ok,
            %{
              "decision" => "refire",
              "outcome" => "candidate",
              "requires_edge_claim?" => false
            }} = Replay.plan_condition(refire_boundary, result, now: @now)

    refire_in_cooldown = Map.put(refire_boundary, "cooldown_minutes", 180)

    assert {:ok, %{"decision" => "cooldown_suppressed_refire", "outcome" => "hold"}} =
             Replay.plan_condition(refire_in_cooldown, result, now: @now)
  end

  test "capture mode sends a bounded event and leaves Triggers and Oban byte-logically unchanged" do
    reference = make_ref()
    Application.put_env(:mcp, :trigger_emits, {:capture, self(), reference})

    triggers_before = trigger_rows()
    fires_before = fire_rows()
    oban_before = oban_count()

    assert Triggers.emit(@event_topic, %{
             source: "withings",
             source_event_id: "group-7",
             weight_kg: 80.5,
             undeclared: "must not cross the capture boundary"
           }) == 0

    assert_receive {:mcp_trigger_event, ^reference, event}
    assert event == captured_body_event()

    assert trigger_rows() == triggers_before
    assert fire_rows() == fires_before
    assert oban_count() == oban_before
  end

  test "capture mode remains non-raising for unknown topics, dead collectors, and invalid modes" do
    reference = make_ref()
    Application.put_env(:mcp, :trigger_emits, {:capture, self(), reference})

    assert Triggers.emit("health.unknown", %{}) == 0
    refute_receive {:mcp_trigger_event, ^reference, _event}

    collector =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    monitor = Process.monitor(collector)
    send(collector, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^collector, :normal}

    Application.put_env(:mcp, :trigger_emits, {:capture, collector, make_ref()})
    assert Triggers.emit(@event_topic, %{source_event_id: "gone"}) == 0

    Application.put_env(:mcp, :trigger_emits, {:capture, :not_a_pid, make_ref()})
    assert Triggers.emit(@event_topic, %{source_event_id: "invalid"}) == 0
  end

  test "event planning stays in parity with the live enqueue boundary" do
    {:ok, trigger} =
      Triggers.create(%{
        name: "replay-parity-#{System.unique_integer([:positive])}",
        event_topic: @event_topic,
        filters: ["weight_kg gte 75"],
        action: "echo",
        payload_template: "{{source_event_id}} weighs {{weight_kg}} kg"
      })

    event = captured_body_event()
    assert {:ok, plan} = Replay.plan_event(trigger, event, event_evidence())

    Application.put_env(:mcp, :trigger_emits, :enabled)
    assert Triggers.emit(event.topic, event.payload) == 1

    [job] =
      all_enqueued(worker: Mcp.Triggers.FireJob)
      |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))

    assert job.args["subject"] == plan["subject"]
    assert job.args["payload"] == plan["snapshot"]
    assert job.args["fire"]["action"] == plan["action"]
    assert job.args["fire"]["rendered"] == plan["rendered"]
    assert job.args["fire"]["snapshot"] == plan["snapshot"]

    filtered = put_in(event.payload["weight_kg"], 70)

    assert {:ok, %{"decision" => "filters", "outcome" => "skip"}} =
             Replay.plan_event(trigger, filtered, event_evidence())

    assert Triggers.emit(filtered.topic, filtered.payload) == 0
  end

  test "condition planning stays in parity with the live state machine" do
    {:ok, trigger} =
      Triggers.create(%{
        name: "condition-parity-#{System.unique_integer([:positive])}",
        kind: "condition",
        metric: "crm.overdue_count",
        op: "gte",
        threshold: "1",
        poll_interval_minutes: 5,
        action: "echo",
        payload_template: "{{metric}} is {{value}} {{unit}}"
      })

    false_result = Mcp.Triggers.Metrics.fetch("crm.overdue_count", %{})

    assert {:ok, %{"decision" => "condition_false", "outcome" => "hold"}} =
             Replay.plan_condition(trigger, false_result, now: @now)

    assert :ok = Triggers.evaluate_condition(trigger["id"])
    assert {:ok, %{"state" => "ok", "fire_count" => 0}} = Triggers.get(trigger["id"])

    make_crm_overdue!()
    {:ok, before_edge} = Triggers.get(trigger["id"])
    true_result = Mcp.Triggers.Metrics.fetch("crm.overdue_count", %{})
    assert {:ok, edge} = Replay.plan_condition(before_edge, true_result, now: @now)
    assert edge["decision"] == "edge"
    assert edge["outcome"] == "candidate"

    assert :ok = Triggers.evaluate_condition(trigger["id"])
    assert {:ok, %{"state" => "firing", "fire_count" => 1}} = Triggers.get(trigger["id"])
    [fire] = Triggers.history(trigger["id"], 5)
    assert fire["snapshot"] == edge["snapshot"]
    assert fire["subject"] == edge["subject"]
    assert fire["detail"] =~ edge["rendered"]

    {:ok, _} = Mcp.Crm.clear_cadence("replay-contact")
    {:ok, before_rearm} = Triggers.get(trigger["id"])
    rearm_result = Mcp.Triggers.Metrics.fetch("crm.overdue_count", %{})

    assert {:ok, %{"decision" => "rearm", "outcome" => "transition", "next_state" => "ok"}} =
             Replay.plan_condition(before_rearm, rearm_result, now: @now)

    assert :ok = Triggers.evaluate_condition(trigger["id"])
    assert {:ok, %{"state" => "ok", "fire_count" => 1}} = Triggers.get(trigger["id"])
  end

  test "pure planning cannot execute actions or mutate any durable state" do
    Application.put_env(:mcp, :cron_agent_request, fn _url, _headers, _body ->
      flunk("replay planning attempted an action")
    end)

    triggers_before = trigger_rows()
    fires_before = fire_rows()
    oban_before = oban_count()

    assert {:ok, event_plan} =
             Replay.plan_event(event_trigger(), captured_body_event(), event_evidence())

    assert {:ok, condition_plan} =
             Replay.plan_condition(
               condition_trigger(),
               {:ok, 80, %{"unit" => "kg"}},
               now: @now
             )

    refute Map.has_key?(event_plan, "fire")
    refute Map.has_key?(condition_plan, "fire")
    assert is_binary(Jason.encode!([event_plan, condition_plan]))

    assert {:error, "invalid_input"} =
             Replay.plan_condition(condition_trigger(), {:ok, 80, %{}}, @now)

    assert trigger_rows() == triggers_before
    assert fire_rows() == fires_before
    assert oban_count() == oban_before
  end

  defp event_trigger do
    %{
      "id" => 17,
      "name" => "body-replay",
      "enabled" => true,
      "kind" => "event",
      "event_topic" => @event_topic,
      "filters" => [%{"field" => "weight_kg", "op" => "gte", "value" => "75"}],
      "once_per_subject" => false,
      "action" => "echo",
      "action_kind" => "command",
      "action_fingerprint" => "fingerprint-17",
      "payload_template" => "{{source_event_id}} weighs {{weight_kg}} kg",
      "cooldown_minutes" => 0,
      "last_fired_at" => nil
    }
  end

  defp condition_trigger do
    %{
      "id" => 23,
      "name" => "weight-replay",
      "enabled" => true,
      "kind" => "condition",
      "state" => "ok",
      "metric" => "health.weight_latest",
      "metric_args" => %{},
      "op" => "gte",
      "threshold" => "75",
      "action" => "echo",
      "action_kind" => "command",
      "action_fingerprint" => "fingerprint-23",
      "payload_template" => "{{metric}} {{value}} {{unit}} on {{date}}",
      "cooldown_minutes" => 0,
      "refire_after_hours" => nil,
      "last_fired_at" => nil
    }
  end

  defp captured_body_event do
    %{
      topic: @event_topic,
      subject: "group-7",
      payload: %{
        "source" => "withings",
        "source_event_id" => "group-7",
        "weight_kg" => 80.5
      }
    }
  end

  defp event_evidence(overrides \\ []) do
    [now: @now, subject_fired?: false, queue_conflict?: false]
    |> Keyword.merge(overrides)
  end

  defp make_crm_overdue! do
    {:ok, _} =
      Mcp.Crm.log_interaction(%{
        contact_uid: "replay-contact",
        contact_name: "Replay Contact",
        kind: "call",
        summary: "historical",
        occurred_on: "2020-01-01"
      })

    {:ok, _} = Mcp.Crm.set_cadence(%{contact_uid: "replay-contact", interval_days: 1})
  end

  defp trigger_rows do
    Mcp.Repos.Triggers.query!("SELECT * FROM triggers ORDER BY id", []).rows
  end

  defp fire_rows do
    Mcp.Repos.Triggers.query!("SELECT * FROM trigger_fires ORDER BY id", []).rows
  end

  defp oban_count, do: Mcp.Repos.Oban.aggregate(Oban.Job, :count, :id)

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
