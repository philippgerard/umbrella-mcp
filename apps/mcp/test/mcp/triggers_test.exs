defmodule Mcp.TriggersTest do
  @moduledoc """
  Triggers domain logic: catalog-validated CRUD, filter evaluation, template
  whitelisting, emit → durable FireJob enqueue (dedup by subject, cooldown),
  the fire path over the test-config `echo` action, test fires, and history.
  The migration seeds the disabled lab-report example — tests account for it.
  """
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Triggers

  @topic "vault.document.classified"

  setup do
    pids =
      for repo <- [Mcp.Repos.Triggers, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    prev_emits = Application.get_env(:mcp, :trigger_emits)
    Application.put_env(:mcp, :trigger_emits, :enabled)

    on_exit(fn ->
      case prev_emits do
        nil -> Application.delete_env(:mcp, :trigger_emits)
        v -> Application.put_env(:mcp, :trigger_emits, v)
      end

      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  defp create!(attrs \\ %{}) do
    {:ok, trigger} =
      Triggers.create(
        Map.merge(
          %{
            name: "t-#{System.unique_integer([:positive])}",
            event_topic: @topic,
            filters: ["doctype eq lab_report"],
            action: "echo",
            payload_template: "doc {{id}}: {{title}}"
          },
          attrs
        )
      )

    trigger
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)

  defp queued_jobs_for(trigger_id) do
    all_enqueued(worker: Mcp.Triggers.FireJob)
    |> Enum.filter(&(&1.args["trigger_id"] == trigger_id))
    |> Enum.sort_by(& &1.args["subject"])
  end

  # ── seeded example ──────────────────────────────────────────────────────────

  test "the seeded lab-report trigger exists, disabled, and re-validates cleanly" do
    seeded = Enum.find(Triggers.list(), &(&1["name"] == "lab-report-to-health"))

    assert seeded, "migration seed missing"
    assert seeded["enabled"] == false
    assert seeded["event_topic"] == @topic
    assert seeded["once_per_subject"] == true
    assert [%{"field" => "doctype", "op" => "eq", "value" => "lab_report"}] = seeded["filters"]

    # a no-op update re-runs full validation (topic, filters, template, action)
    assert {:ok, _} = Triggers.update(seeded["id"], %{})
  end

  test "the food photo completion follow-up is disabled and channel-neutral" do
    seeded = Enum.find(Triggers.list(), &(&1["name"] == "food-photo-analysis-follow-up"))

    assert seeded, "food analysis follow-up seed missing"
    assert seeded["enabled"] == false
    assert seeded["event_topic"] == "food.entry.analysis_completed"
    assert seeded["once_per_subject"] == true
    assert seeded["action"] == "prompt"
    assert seeded["payload_template"] =~ "food_get_entry"
    assert seeded["payload_template"] =~ "Return the summary only as the automation result"
    assert seeded["payload_template"] =~ "do not contact an external recipient"
  end

  # ── validation ──────────────────────────────────────────────────────────────

  test "create validates topic, filters, action, template, kind, and name uniqueness" do
    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               event_topic: "nope",
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "unknown event_topic"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               event_topic: @topic,
               filters: ["nofield eq 1"],
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "unknown filter field"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               event_topic: @topic,
               filters: ["doctype resembles lab"],
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "unknown filter op"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               event_topic: @topic,
               action: "bogus",
               payload_template: ""
             })

    assert msg =~ "unknown action"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               event_topic: @topic,
               action: "echo",
               payload_template: "hello {{body_text}}"
             })

    assert msg =~ "unknown fields: body_text"

    assert {:error, msg} =
             Triggers.create(%{
               name: "x",
               kind: "condition",
               event_topic: @topic,
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "metric is required"

    t = create!()

    assert {:error, msg} =
             Triggers.create(%{
               name: t["name"],
               event_topic: @topic,
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "already exists"
  end

  test "available actions = cron registry (echo from test config) + built-in notify" do
    names = Triggers.available_actions() |> Enum.map(& &1["name"])
    assert "echo" in names
    assert "notify" in names
  end

  # ── filters + templates ─────────────────────────────────────────────────────

  test "filters_match?: eq/neq loose numerics, contains, numeric comparators" do
    assert Triggers.filters_match?(
             [%{"field" => "doctype", "op" => "eq", "value" => "lab_report"}],
             %{"doctype" => "lab_report"}
           )

    assert Triggers.filters_match?(
             [%{"field" => "page_count", "op" => "eq", "value" => "3"}],
             %{"page_count" => 3}
           )

    assert Triggers.filters_match?(
             [%{"field" => "title", "op" => "contains", "value" => "blut"}],
             %{"title" => "Blutbild Q2"}
           )

    assert Triggers.filters_match?(
             [%{"field" => "page_count", "op" => "gte", "value" => "2"}],
             %{"page_count" => 2}
           )

    refute Triggers.filters_match?(
             [%{"field" => "page_count", "op" => "lt", "value" => "2"}],
             %{"page_count" => "not-a-number"}
           )

    refute Triggers.filters_match?(
             [
               %{"field" => "doctype", "op" => "eq", "value" => "lab_report"},
               %{"field" => "page_count", "op" => "gt", "value" => "10"}
             ],
             %{"doctype" => "lab_report", "page_count" => 3}
           )
  end

  test "render_template interpolates only declared fields" do
    rendered =
      Triggers.render_template(
        "doc {{id}} \"{{title}}\" {{unknown}}",
        @topic,
        %{"id" => 7, "title" => "Blutbild"}
      )

    assert rendered == "doc 7 \"Blutbild\" {{unknown}}"
  end

  # ── emit → enqueue ──────────────────────────────────────────────────────────

  test "emit enqueues a FireJob for matching enabled triggers only" do
    t = create!()
    create!(%{filters: ["doctype eq invoice"]})
    create!(%{enabled: false})

    assert Triggers.emit(@topic, %{id: 7, doctype: "lab_report", title: "Blutbild"}) == 1

    assert_enqueued(
      worker: Mcp.Triggers.FireJob,
      args: %{"trigger_id" => t["id"], "subject" => "7"}
    )
  end

  test "emit tolerates unknown topics and never raises" do
    assert Triggers.emit("no.such.topic", %{id: 1}) == 0
  end

  test "once_per_subject dedups against recorded fires (test fires excluded)" do
    t = create!(%{once_per_subject: true})

    # a real recorded fire for subject 7 blocks re-emitting for 7
    {:ok, _} = Triggers.execute_fire(t["id"], %{"id" => 7, "doctype" => "lab_report"}, "7")
    assert Triggers.emit(@topic, %{id: 7, doctype: "lab_report"}) == 0
    assert Triggers.emit(@topic, %{id: 8, doctype: "lab_report"}) == 1

    # test fires do not consume the subject
    t2 = create!(%{once_per_subject: true})
    {:ok, _} = Triggers.fire_now(t2["id"])
    assert Triggers.emit(@topic, %{id: 9, doctype: "lab_report"}) == 2
  end

  test "cooldown_minutes blocks a re-fire inside the window" do
    t = create!(%{cooldown_minutes: 60})
    {:ok, _} = Triggers.execute_fire(t["id"], %{"id" => 1, "doctype" => "lab_report"}, "1")

    assert Triggers.emit(@topic, %{id: 2, doctype: "lab_report"}) == 0
  end

  # ── firing ──────────────────────────────────────────────────────────────────

  test "execute_fire runs the action, records the fire, and updates the trigger" do
    t = create!(%{payload_template: "hello {{title}}"})

    {:ok, %{"status" => "ok", "detail" => detail}} =
      Triggers.execute_fire(t["id"], %{"id" => 1, "title" => "Blutbild"}, "1")

    assert detail =~ "hello Blutbild"

    {:ok, after_fire} = Triggers.get(t["id"])
    assert after_fire["fire_count"] == 1
    assert after_fire["last_status"] == "ok"

    [fire] = Triggers.history(t["id"])
    assert fire["status"] == "ok"
    assert fire["subject"] == "1"
    assert fire["test"] == false
    assert fire["snapshot"]["title"] == "Blutbild"
    assert is_integer(fire["duration_ms"])
  end

  test "prompt trigger records the structured wake outcome instead of HTTP status alone" do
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
      {:ok, %{status: 200, body: ~s({"success":true,"turn_completed":true})}}
    end)

    successful = create!(%{action: "prompt"})

    assert {:ok, %{"status" => "ok", "detail" => "HTTP 200: Agent wake succeeded"}} =
             Triggers.execute_fire(
               successful["id"],
               %{"id" => 1, "title" => "Result"},
               "1"
             )

    assert {:ok, %{"last_status" => "ok"}} = Triggers.get(successful["id"])
    assert [%{"status" => "ok"}] = Triggers.history(successful["id"])

    Application.put_env(:mcp, :cron_agent_request, fn _url, _headers, _body ->
      {:ok,
       %{
         status: 200,
         body: ~s({"success":false,"turn_completed":false,"error":"private-token-do-not-retain"})
       }}
    end)

    failed = create!(%{action: "prompt"})

    assert {:ok, %{"status" => "error", "detail" => detail}} =
             Triggers.execute_fire(failed["id"], %{"id" => 2, "title" => "Result"}, "2")

    assert detail =~ "success=false"
    assert detail =~ "turn_completed=false"
    assert detail =~ "error present"
    refute detail =~ "private-token-do-not-retain"
    assert byte_size(detail) <= 160

    assert {:ok, %{"last_status" => "error", "last_detail" => ^detail}} =
             Triggers.get(failed["id"])

    assert [%{"status" => "error", "detail" => ^detail}] =
             Triggers.history(failed["id"])
  end

  test "FireJob performs the bound event effect and discards it after deletion" do
    t = create!()

    assert Triggers.emit(@topic, %{id: 1, doctype: "lab_report", title: "Original"}) == 1

    [job] =
      all_enqueued(worker: Mcp.Triggers.FireJob)
      |> Enum.filter(&(&1.args["trigger_id"] == t["id"]))

    assert job.args["expected"]["payload_template"] == "doc {{id}}: {{title}}"
    assert job.args["fire"]["rendered"] == "doc 1: Original"

    assert :ok =
             Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})

    assert [_] = Triggers.history(t["id"])
    assert {:ok, _} = Triggers.delete(t["id"])

    assert {:discard, detail} = Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})
    assert detail =~ "drift"
  end

  test "an event queued under an old rule cannot fire a newly approved definition" do
    t = create!(%{payload_template: "old {{id}}"})

    assert Triggers.emit(@topic, %{id: 7, doctype: "lab_report", title: "Original"}) == 1

    [job] =
      all_enqueued(worker: Mcp.Triggers.FireJob)
      |> Enum.filter(&(&1.args["trigger_id"] == t["id"]))

    assert job.args["fire"]["rendered"] == "old 7"

    assert {:ok, updated} =
             Triggers.update(t["id"], %{
               filters: ["doctype eq invoice"],
               payload_template: "new {{id}}"
             })

    assert updated["payload_template"] == "new {{id}}"
    assert {:discard, detail} = Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})
    assert detail =~ "drift"
    assert Triggers.history(t["id"]) == []
  end

  test "an unbound legacy FireJob fails closed" do
    assert {:discard, detail} =
             Mcp.Triggers.FireJob.perform(%Oban.Job{
               args: %{"trigger_id" => 999_999, "payload" => %{}, "subject" => nil}
             })

    assert detail =~ "unbound legacy"
  end

  test "durable workers atomically lease a cooldown across distinct burst subjects" do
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
      send(parent, {:trigger_action_started, self()})

      receive do
        :release_trigger_action -> {:ok, %{status: 200, body: "ok"}}
      end
    end)

    t = create!(%{action: "prompt", cooldown_minutes: 60})

    assert Triggers.emit(@topic, %{id: 11, doctype: "lab_report", title: "First"}) == 1
    assert Triggers.emit(@topic, %{id: 12, doctype: "lab_report", title: "Second"}) == 1

    [first_job, second_job] = queued_jobs_for(t["id"])

    first =
      Task.async(fn ->
        Mcp.Triggers.FireJob.perform(%Oban.Job{args: first_job.args})
      end)

    assert_receive {:trigger_action_started, action_pid}, 1_000

    assert [[token, lease_until]] =
             Mcp.Repos.Triggers.query!(
               "SELECT fire_claim_token, fire_claim_until FROM triggers WHERE id = ?",
               [t["id"]]
             ).rows

    assert is_binary(token)
    assert is_binary(lease_until)

    assert {:snooze, 5} =
             Mcp.Triggers.FireJob.perform(%Oban.Job{args: second_job.args})

    assert Triggers.history(t["id"]) == []

    send(action_pid, :release_trigger_action)
    assert :ok = Task.await(first, 1_000)

    # Retrying the busy job after the winner commits observes the cooldown and
    # completes without executing a second action.
    assert :ok = Mcp.Triggers.FireJob.perform(%Oban.Job{args: second_job.args})
    refute_receive {:trigger_action_started, _other_pid}, 50

    assert [_fire] = Triggers.history(t["id"])
    assert {:ok, after_fire} = Triggers.get(t["id"])
    assert after_fire["fire_count"] == 1

    assert [[nil, nil]] =
             Mcp.Repos.Triggers.query!(
               "SELECT fire_claim_token, fire_claim_until FROM triggers WHERE id = ?",
               [t["id"]]
             ).rows
  end

  test "a busy FireJob snoozes and may claim an expired orphaned lease" do
    t = create!(%{cooldown_minutes: 60})

    assert Triggers.emit(@topic, %{id: 21, doctype: "lab_report", title: "Lease"}) == 1
    [job] = queued_jobs_for(t["id"])

    Mcp.Repos.Triggers.query!(
      """
      UPDATE triggers
      SET fire_claim_token = 'orphaned',
          fire_claim_until = datetime('now', '+10 minutes')
      WHERE id = ?
      """,
      [t["id"]]
    )

    assert {:snooze, 5} = Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})
    assert Triggers.history(t["id"]) == []

    Mcp.Repos.Triggers.query!(
      "UPDATE triggers SET fire_claim_until = datetime('now', '-1 second') WHERE id = ?",
      [t["id"]]
    )

    assert :ok = Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})
    assert [_fire] = Triggers.history(t["id"])
  end

  test "once-per-subject is rechecked after a durable job acquires the lease" do
    t = create!(%{once_per_subject: true})

    assert Triggers.emit(@topic, %{id: 31, doctype: "lab_report", title: "Once"}) == 1
    [job] = queued_jobs_for(t["id"])

    assert :ok = Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})
    assert :ok = Mcp.Triggers.FireJob.perform(%Oban.Job{args: job.args})
    assert [_fire] = Triggers.history(t["id"])
  end

  test "a disabled trigger does not fire from the queue, but fire_now tests it anyway" do
    t = create!(%{enabled: false})

    {:ok, %{"status" => "skipped"}} =
      Triggers.execute_fire(t["id"], %{"id" => 1}, "1")

    assert Triggers.history(t["id"]) == []

    {:ok, %{"status" => "ok"}} = Triggers.fire_now(t["id"])
    [fire] = Triggers.history(t["id"])
    assert fire["test"] == true
    assert fire["snapshot"]["title"] == "test"
  end

  test "the built-in notify action fires without a webhook configured (logs)" do
    t = create!(%{action: "notify", payload_template: "ping {{id}}"})
    {:ok, %{"status" => "ok"}} = Triggers.execute_fire(t["id"], %{"id" => 5}, "5")
  end

  # ── update / delete ─────────────────────────────────────────────────────────

  test "update edits fields partially, toggles enabled, and re-validates" do
    t = create!()

    {:ok, updated} =
      Triggers.update(t["id"], %{
        filters: ["doctype eq invoice", "page_count gte 2"],
        cooldown_minutes: 5,
        enabled: false
      })

    assert length(updated["filters"]) == 2
    assert updated["cooldown_minutes"] == 5
    assert updated["enabled"] == false
    # untouched fields kept
    assert updated["payload_template"] == t["payload_template"]

    assert {:error, msg} = Triggers.update(t["id"], %{payload_template: "{{nope}}"})
    assert msg =~ "unknown fields"

    other = create!()
    assert {:error, msg} = Triggers.update(t["id"], %{name: other["name"]})
    assert msg =~ "already exists"
  end

  test "delete removes the trigger and its history" do
    t = create!()
    {:ok, _} = Triggers.execute_fire(t["id"], %{"id" => 1}, "1")

    {:ok, %{"deleted" => true}} = Triggers.delete(t["id"])
    assert {:error, _} = Triggers.get(t["id"])
    assert Triggers.history(t["id"]) == []
    assert {:error, _} = Triggers.delete(t["id"])
  end
end
