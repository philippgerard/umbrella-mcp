defmodule Mcp.TriggerEmitsTest do
  @moduledoc """
  PR-H1 cross-context emit anchors: approvals terminal transitions, the shared
  health upserts (with backfill suppression), food pipeline outcomes + the
  over-budget day check, and zettel note posts. Each test stages an enabled
  trigger on the topic and drives the REAL context write, asserting the durable
  FireJob (payload scalars only — never body text, never the flagged-marker
  names).
  """
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import Ecto.Query

  alias Mcp.Triggers
  alias Mcp.Triggers.Topics

  @new_topics ~w(
    approval.resolved approval.auto_executed
    health.biometric.recorded health.body.measured health.blood_panel.recorded
    food.day.over_budget food.entry.needs_review food.entry.analysis_completed
    zettel.note.posted
    insights.pattern.changed
  )

  setup do
    pids =
      for repo <- [
            Mcp.Repos.Triggers,
            Mcp.Repos.Oban,
            Mcp.Repos.Approvals,
            Mcp.Repos.Health,
            Mcp.Repos.Food,
            Mcp.Repos.Llm,
            Mcp.Repos.Zettel
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    prev_llm = Application.get_env(:mcp, :llm_request)
    prev_emits = Application.get_env(:mcp, :trigger_emits)
    Application.put_env(:mcp, :trigger_emits, :enabled)

    on_exit(fn ->
      restore_env(:llm_request, prev_llm)
      restore_env(:trigger_emits, prev_emits)
      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, val), do: Application.put_env(:mcp, key, val)

  defp create_trigger!(topic, template, attrs \\ %{}) do
    {:ok, trigger} =
      Triggers.create(
        Map.merge(
          %{
            name: "t-#{System.unique_integer([:positive])}",
            event_topic: topic,
            action: "echo",
            payload_template: template
          },
          attrs
        )
      )

    trigger
  end

  defp fires_for(trigger) do
    all_enqueued(worker: Mcp.Triggers.FireJob)
    |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))
  end

  # ── catalog ─────────────────────────────────────────────────────────────────

  test "the PR-H1 topics are declared, each with its subject among the fields" do
    for topic <- @new_topics do
      assert %{"subject" => subject, "fields" => fields} = Topics.get(topic),
             "missing topic #{topic}"

      assert subject in fields, "#{topic}: subject #{subject} not in fields"
    end
  end

  # ── approvals ───────────────────────────────────────────────────────────────

  test "denying a staged action emits approval.resolved with status denied" do
    trigger = create_trigger!("approval.resolved", "{{tool}} -> {{status}}")

    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/x"}, connection_id: "c1")
    {:ok, _} = Mcp.Approvals.deny(row.id)

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == row.id
    assert job.args["payload"]["status"] == "denied"
    assert job.args["payload"]["tool"] == "cal.delete_event"
    assert job.args["payload"]["connection_id"] == "c1"
  end

  test "the expiry sweep emits approval.resolved with status expired" do
    trigger =
      create_trigger!("approval.resolved", "{{id}}", %{filters: ["status eq expired"]})

    {:ok, row} = Mcp.Approvals.stage("cal.delete_event", %{"href" => "/y"}, ttl: 0)
    assert Mcp.Approvals.sweep_expired() >= 1

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == row.id
    assert job.args["payload"]["status"] == "expired"
  end

  # ── health ──────────────────────────────────────────────────────────────────

  test "a biometric upsert emits health.biometric.recorded keyed source|date" do
    trigger = create_trigger!("health.biometric.recorded", "recovery {{recovery_score}}")

    Mcp.Health.upsert_biometric_daily(%{
      "source" => "manual",
      "local_date" => "2026-07-11",
      "recovery_score" => 30
    })

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == "manual|2026-07-11"
    assert job.args["payload"]["recovery_score"] == 30
    assert job.args["payload"]["operation"] == "inserted"
  end

  test "suppress_events (sync backfill) skips the biometric emit" do
    trigger = create_trigger!("health.biometric.recorded", "{{key}}")

    Mcp.Health.upsert_biometric_daily(
      %{"source" => "whoop", "local_date" => "2026-01-01", "recovery_score" => 99},
      suppress_events: true,
      provider_compatibility: true
    )

    assert fires_for(trigger) == []
  end

  test "normalized WHOOP emits only after the compatibility transaction commits" do
    trigger = create_trigger!("health.biometric.recorded", "{{key}}")
    {cycle, recovery, sleep} = whoop_payloads()

    assert {:ok, _} =
             Mcp.Health.Whoop.Normalizer.ingest_cycle_group(
               cycle,
               recovery,
               sleep,
               "Europe/Berlin",
               connection_id: "account:trigger-test"
             )

    assert [_job] = fires_for(trigger)

    assert {:ok, %{"operation" => "duplicate"}} =
             Mcp.Health.Whoop.Normalizer.ingest_cycle_group(
               cycle,
               recovery,
               sleep,
               "Europe/Berlin",
               connection_id: "account:trigger-test"
             )

    assert [_job] = fires_for(trigger)

    Mcp.Repos.Health.query!(
      "UPDATE biometric_daily SET recovery_score = 999 WHERE source_event_id = 'whoop-cycle-trigger-cycle'",
      []
    )

    corrected =
      recovery
      |> Map.put("updated_at", "2026-07-12T08:00:00Z")
      |> put_in(["score", "recovery_score"], 80)

    assert {:error, %{"code" => "legacy_projection_drift"}} =
             Mcp.Health.Whoop.Normalizer.ingest_cycle_group(
               cycle,
               corrected,
               sleep,
               "Europe/Berlin",
               connection_id: "account:trigger-test"
             )

    assert [_job] = fires_for(trigger)
  end

  test "normalized recovery backfills materialize compatibility without emitting" do
    trigger = create_trigger!("health.biometric.recorded", "{{key}}")
    {cycle, recovery, sleep} = whoop_payloads()

    assert {:ok, _} =
             Mcp.Health.Whoop.Normalizer.ingest_cycle_group(
               cycle,
               recovery,
               sleep,
               "Europe/Berlin",
               connection_id: "account:trigger-test",
               projection_mode: "recovery_backfill"
             )

    assert fires_for(trigger) == []

    assert %{rows: [[70]]} =
             Mcp.Repos.Health.query!(
               "SELECT recovery_score FROM biometric_daily WHERE source_event_id = 'whoop-cycle-trigger-cycle'",
               []
             )
  end

  test "a body-composition upsert emits health.body.measured" do
    trigger =
      create_trigger!("health.body.measured", "{{weight_kg}} kg", %{
        filters: ["weight_kg lte 80"]
      })

    Mcp.Health.upsert_body_composition(
      %{
        "source" => "withings",
        "source_event_id" => "withings-grp-1",
        "measured_at" => "2026-07-11T07:00:00Z",
        "weight_kg" => 79.5
      },
      provider_compatibility: true
    )

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == "withings-grp-1"
    assert job.args["payload"]["weight_kg"] == 79.5
  end

  test "a blood-panel upsert emits flagged_count as a number, never the names" do
    trigger =
      create_trigger!("health.blood_panel.recorded", "{{flagged_count}} flagged", %{
        filters: ["flagged_count gte 1"]
      })

    Mcp.Health.upsert_blood_panel(%{
      "source" => "vault",
      "source_event_id" => "doc-42",
      "sampled_at" => "2026-07-01T08:00:00Z",
      "lab" => "Example Lab",
      "markers" => [
        %{"marker" => "ldl", "value" => 190.0, "unit" => "mg/dL", "flag" => "high"},
        %{"marker" => "hdl", "value" => 60.0, "unit" => "mg/dL", "flag" => "normal"}
      ]
    })

    assert [job] = fires_for(trigger)
    assert job.args["payload"]["flagged_count"] == 1
    assert job.args["payload"]["markers_count"] == 2
    refute Map.has_key?(job.args["payload"], "flagged")
  end

  defp whoop_payloads do
    cycle = %{
      "id" => "trigger-cycle",
      "start" => "2026-07-10T21:00:00Z",
      "end" => "2026-07-11T21:00:00Z",
      "score_state" => "SCORED",
      "score" => %{"strain" => 8.0}
    }

    recovery = %{
      "cycle_id" => "trigger-cycle",
      "sleep_id" => "trigger-sleep",
      "score_state" => "SCORED",
      "score" => %{"recovery_score" => 70, "hrv_rmssd_milli" => 40.0}
    }

    sleep = %{
      "id" => "trigger-sleep",
      "start" => "2026-07-10T21:00:00Z",
      "end" => "2026-07-11T05:00:00Z",
      "score_state" => "SCORED",
      "score" => %{"stage_summary" => %{"total_in_bed_time_milli" => 28_800_000}}
    }

    {cycle, recovery, sleep}
  end

  # ── food ────────────────────────────────────────────────────────────────────

  # Text analysis is asynchronous now, so the emit anchor moved from the log
  # call to the worker: logging only reserves the row, and the outcome topic
  # fires when the pipeline reaches a terminal state.
  test "a pipeline that cannot analyze emits food.entry.needs_review" do
    trigger = create_trigger!("food.entry.needs_review", "entry {{entry_id}}: {{status}}")
    Application.put_env(:mcp, :llm_request, fn _m, _model, _msgs, _opts -> {:error, "down"} end)

    {:ok, resp} = Mcp.Food.log_food(%{"description" => "mystery bowl"})
    assert fires_for(trigger) == []

    run_food_analysis!(resp["entry_id"])

    assert [job] = fires_for(trigger)
    assert job.args["payload"]["entry_id"] == resp["entry_id"]
    assert job.args["payload"]["status"] == "failed"
    assert job.args["payload"]["input_modality"] == "text"
  end

  test "a terminal photo pipeline emits the background-analysis follow-up" do
    trigger =
      create_trigger!(
        "food.entry.analysis_completed",
        "fetch {{entry_id}} after {{status}}",
        %{once_per_subject: true}
      )

    now = System.system_time(:millisecond)

    entry =
      Mcp.Repos.Food.insert!(%Mcp.Food.Entry{
        logged_at: now,
        eaten_at: now,
        local_date: Mcp.Food.today_local_date(),
        input_modality: "image",
        status: "unanalyzed",
        status_reason: "analysis running"
      })

    assert {:ok, :finalized} =
             Mcp.Food.finalize_entry(entry.id, %{
               "status" => "analyzed",
               "status_reason" => nil,
               "items" => []
             })

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == "#{entry.id}|analyzed"
    assert job.args["payload"]["completion_key"] == "#{entry.id}|analyzed"

    Mcp.Food.notify_analysis_completed(entry.id)
    assert [_job] = fires_for(trigger)

    Mcp.Repos.Food.update_all(
      from(e in Mcp.Food.Entry, where: e.id == ^entry.id),
      set: [status: "failed"]
    )

    Mcp.Food.notify_analysis_completed(entry.id)
    assert jobs = fires_for(trigger)

    assert jobs |> Enum.map(& &1.args["subject"]) |> MapSet.new() ==
             MapSet.new(["#{entry.id}|analyzed", "#{entry.id}|failed"])

    assert job.args["payload"]["entry_id"] == entry.id
    assert job.args["payload"]["status"] == "analyzed"
  end

  test "a log that lands past the base kcal goal emits food.day.over_budget once-per-date" do
    trigger = create_trigger!("food.day.over_budget", "over by {{kcal_over}}")
    Application.put_env(:mcp, :llm_request, fn _m, _model, _msgs, _opts -> {:error, "down"} end)

    {:ok, _} =
      Mcp.Food.set_goals(%{
        "daily_kcal" => 100,
        "daily_protein_g" => 100,
        "daily_carbs_g" => 100,
        "daily_fat_g" => 40
      })

    now = System.system_time(:millisecond)

    Mcp.Repos.Food.insert!(%Mcp.Food.Entry{
      logged_at: now,
      eaten_at: now,
      local_date: Mcp.Food.today_local_date(),
      input_modality: "text",
      status: "analyzed",
      total_kcal: 900.0
    })

    {:ok, resp} = Mcp.Food.log_food(%{"description" => "one more bite"})
    run_food_analysis!(resp["entry_id"])

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == Mcp.Food.today_local_date()
    assert job.args["payload"]["kcal_over"] == 800.0
    assert job.args["payload"]["kcal_goal"] == 100.0
  end

  test "no goal set means no over-budget emit" do
    trigger = create_trigger!("food.day.over_budget", "{{local_date}}")
    Application.put_env(:mcp, :llm_request, fn _m, _model, _msgs, _opts -> {:error, "down"} end)

    {:ok, resp} = Mcp.Food.log_food(%{"description" => "unbudgeted snack"})
    run_food_analysis!(resp["entry_id"])

    assert fires_for(trigger) == []
  end

  # Drives the async food pipeline to a terminal state in-line, the way Oban
  # would. Attempt 3 of 3 so a retryable outcome still finalizes.
  defp run_food_analysis!(entry_id) do
    Mcp.Food.LogFoodWorker.perform(%Oban.Job{
      args: %{"entry_id" => entry_id},
      attempt: 3,
      max_attempts: 3
    })
  end

  # ── zettel ──────────────────────────────────────────────────────────────────

  test "posting a note emits zettel.note.posted without the content" do
    trigger =
      create_trigger!("zettel.note.posted", "note {{id}} from {{from_agent}}", %{
        filters: ["to_agent eq owner"]
      })

    %{"id" => id} = Mcp.Zettel.post_note("lethe", "owner", "the secret body text")

    assert [job] = fires_for(trigger)
    assert job.args["subject"] == to_string(id)
    assert job.args["payload"]["from_agent"] == "lethe"
    refute inspect(job.args) =~ "secret body"
  end
end
