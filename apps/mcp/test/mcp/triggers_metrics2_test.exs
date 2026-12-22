defmodule Mcp.TriggersMetrics2Test do
  @moduledoc """
  PR-H2: the second metric wave + the engine refinements it forced — the
  `{:no_value, reason}` outcome (recorded, never notified, armed state
  untouched), cost-based poll-interval floors (remote ≥ 15m, expensive ≥ 60m;
  only a CHANGED poll/metric re-validates on update), and the new resolvers
  (alpaca account/position via the `:alpaca_request` seam, bank totals,
  caffeine, staleness heartbeats).
  """
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Triggers
  alias Mcp.Triggers.Metrics

  setup do
    pids =
      for repo <- [
            Mcp.Repos.Triggers,
            Mcp.Repos.Oban,
            Mcp.Repos.Bank,
            Mcp.Repos.Food,
            Mcp.Repos.Health,
            Mcp.Repos.Logbook
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    Application.put_env(:mcp, :alpaca_api_key, "key-test")
    Application.put_env(:mcp, :alpaca_secret_key, "secret-test")
    Application.put_env(:mcp, :alpaca_paper, true)

    on_exit(fn ->
      Application.delete_env(:mcp, :alpaca_api_key)
      Application.delete_env(:mcp, :alpaca_secret_key)
      Application.delete_env(:mcp, :alpaca_paper)
      Application.delete_env(:mcp, :alpaca_request)
      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  defp stub_alpaca(fun), do: Application.put_env(:mcp, :alpaca_request, fun)

  defp alpaca_ok(status, body), do: {:ok, %Finch.Response{status: status, body: body}}

  defp seed_balance!(currency, cents) do
    Mcp.Repos.Bank.insert!(
      %Mcp.Bank.Session{
        session_id: "sess-1",
        aspsp_name: "Testbank",
        aspsp_country: "DE",
        psu_type: "personal",
        created_at: "2026-07-11T05:00:00Z"
      },
      on_conflict: :nothing
    )

    Mcp.Repos.Bank.insert!(
      %Mcp.Bank.Account{uid: "acct-1", session_id: "sess-1", currency: currency},
      on_conflict: :nothing
    )

    Mcp.Repos.Bank.insert!(%Mcp.Bank.BalanceHistory{
      account_uid: "acct-1",
      snapshot_at: "2026-07-11T06:00:00Z",
      balance_type: "closingBooked",
      amount_cents: cents,
      currency: currency
    })
  end

  defp create_balance_rule!(attrs \\ %{}) do
    {:ok, t} =
      Triggers.create(
        Map.merge(
          %{
            name: "m2-#{System.unique_integer([:positive])}",
            kind: "condition",
            metric: "bank.total_balance",
            metric_args: %{"currency" => "EUR"},
            op: "gte",
            threshold: "1",
            poll_interval_minutes: 5,
            action: "echo",
            payload_template: "{{value}} {{unit}}"
          },
          attrs
        )
      )

    t
  end

  # ── poll-interval floors ────────────────────────────────────────────────────

  test "remote metrics floor the poll interval at 15 minutes" do
    assert {:error, msg} =
             Triggers.create(%{
               name: "floor-r",
               kind: "condition",
               metric: "alpaca.account_equity",
               op: "lt",
               threshold: "1000",
               poll_interval_minutes: 5,
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "at least 15"

    {:ok, t} =
      Triggers.create(%{
        name: "floor-r-default",
        kind: "condition",
        metric: "alpaca.account_equity",
        op: "lt",
        threshold: "1000",
        action: "echo",
        payload_template: ""
      })

    assert t["poll_interval_minutes"] == 15
  end

  test "expensive metrics floor at 60 minutes and default to it" do
    assert {:error, msg} =
             Triggers.create(%{
               name: "floor-x",
               kind: "condition",
               metric: "parqet.net_worth",
               op: "lt",
               threshold: "100000",
               poll_interval_minutes: 30,
               action: "echo",
               payload_template: ""
             })

    assert msg =~ "at least 60"

    {:ok, t} =
      Triggers.create(%{
        name: "floor-x-default",
        kind: "condition",
        metric: "parqet.net_worth",
        op: "lt",
        threshold: "100000",
        action: "echo",
        payload_template: ""
      })

    assert t["poll_interval_minutes"] == 60
  end

  test "an unrelated update keeps a pre-floor poll; touching poll re-validates" do
    {:ok, t} =
      Triggers.create(%{
        name: "legacy-poll",
        kind: "condition",
        metric: "alpaca.account_equity",
        op: "lt",
        threshold: "1000",
        poll_interval_minutes: 15,
        action: "echo",
        payload_template: ""
      })

    # simulate a rule created before the floors existed
    Mcp.Repos.Triggers.query!("UPDATE triggers SET poll_interval_minutes = 5 WHERE id = ?", [
      t["id"]
    ])

    assert {:ok, updated} = Triggers.update(t["id"], %{name: "legacy-poll-renamed"})
    assert updated["poll_interval_minutes"] == 5

    assert {:error, msg} = Triggers.update(t["id"], %{poll_interval_minutes: 5})
    assert msg =~ "at least 15"
  end

  # ── the no-value outcome ────────────────────────────────────────────────────

  test "a no-value poll is recorded without erroring, firing, or disarming" do
    t = create_balance_rule!()

    assert :ok = Triggers.evaluate_condition(t["id"])

    {:ok, after_eval} = Triggers.get(t["id"])
    assert after_eval["last_status"] == "no_value"
    assert after_eval["last_detail"] =~ "EUR"
    assert after_eval["state"] == "ok"
    assert Triggers.history(t["id"]) == []

    # once a snapshot exists the same rule fires on the next poll (still armed)
    seed_balance!("EUR", 250_00)
    assert :ok = Triggers.evaluate_condition(t["id"])

    {:ok, fired} = Triggers.get(t["id"])
    assert fired["state"] == "firing"
    assert [%{"status" => "ok"}] = Triggers.history(t["id"])
  end

  test "fire_now reports a no-value metric instead of firing" do
    t = create_balance_rule!()
    assert {:error, msg} = Triggers.fire_now(t["id"])
    assert msg =~ "no value"
  end

  # ── resolvers ───────────────────────────────────────────────────────────────

  test "bank.total_balance sums the latest snapshots in the asked currency" do
    seed_balance!("EUR", 123_456)

    assert {:ok, value, %{"unit" => "EUR"}} =
             Metrics.fetch("bank.total_balance", %{currency: "eur"})

    assert value == 1234.56

    assert {:no_value, _} = Metrics.fetch("bank.total_balance", %{currency: "CHF"})
  end

  test "alpaca.account_equity parses the string amounts and validates field" do
    stub_alpaca(fn :get, _url, nil ->
      alpaca_ok(200, ~s({"equity":"2500.50","cash":"100.25","buying_power":"4001.00"}))
    end)

    assert {:ok, 2500.5, %{"unit" => "USD", "field" => "equity"}} =
             Metrics.fetch("alpaca.account_equity", %{})

    assert {:ok, 4001.0, %{"field" => "buying_power"}} =
             Metrics.fetch("alpaca.account_equity", %{field: "buying_power"})

    assert {:error, msg} = Metrics.fetch("alpaca.account_equity", %{field: "margin"})
    assert msg =~ "field must be one of"
  end

  test "alpaca.position_pl treats a flat position (404) as no value" do
    stub_alpaca(fn :get, _url, nil ->
      alpaca_ok(404, ~s({"message":"position does not exist"}))
    end)

    assert {:no_value, msg} = Metrics.fetch("alpaca.position_pl", %{symbol: "INTC"})
    assert msg =~ "INTC"

    stub_alpaca(fn :get, _url, nil ->
      alpaca_ok(200, ~s({"symbol":"INTC","unrealized_pl":"-12.5"}))
    end)

    assert {:ok, -12.5, %{"unit" => "USD"}} =
             Metrics.fetch("alpaca.position_pl", %{symbol: "INTC"})
  end

  test "food.caffeine_current_mg reads zero on an empty log" do
    assert {:ok, mg, %{"unit" => "mg"}} = Metrics.fetch("food.caffeine_current_mg", %{})
    assert mg == 0.0
  end

  test "health.sync_stale_hours: bad source errors, never-synced is no value, a sync dates it" do
    assert {:error, msg} = Metrics.fetch("health.sync_stale_hours", %{source: "oura"})
    assert msg =~ "whoop or withings"

    assert {:no_value, msg} = Metrics.fetch("health.sync_stale_hours", %{source: "whoop"})
    assert msg =~ "never synced"

    Mcp.Health.Providers.record_sync("whoop", "cycles_workouts", %{
      last_run_at: System.system_time(:millisecond),
      last_success_at: System.system_time(:millisecond) - 7_200_000,
      last_error: nil,
      last_row_count: 3
    })

    assert {:ok, hours, %{"unit" => "hours"}} =
             Metrics.fetch("health.sync_stale_hours", %{source: "whoop"})

    assert_in_delta hours, 2.0, 0.2
  end

  test "logbook.stale_hours: empty is no value, a fresh entry reads ~zero" do
    assert {:no_value, _} = Metrics.fetch("logbook.stale_hours", %{})

    Mcp.Logbook.write("lethe", "heartbeat")

    assert {:ok, hours, %{"unit" => "hours", "agent" => "lethe"}} =
             Metrics.fetch("logbook.stale_hours", %{})

    assert_in_delta hours, 0.0, 0.2
  end

  defp backdate_entries(agent, days) do
    Mcp.Repos.Logbook.query!(
      "UPDATE log_entries SET created_at = datetime('now', '-' || ? || ' days') WHERE agent = ?",
      [days, agent]
    )
  end

  test "logbook.upkeep_age_days: no entries is no value, then never_ran, then the last run" do
    assert {:no_value, msg} = Metrics.fetch("logbook.upkeep_age_days", %{agent: "lethe"})
    assert msg =~ "lethe has no logbook entries"

    Mcp.Logbook.write("lethe", "heartbeat")
    backdate_entries("lethe", 12)

    assert {:ok, 12, %{"unit" => "days", "never_ran" => true}} =
             Metrics.fetch("logbook.upkeep_age_days", %{agent: "lethe"})

    assert {:ok, _} = Mcp.Logbook.Upkeep.report("lethe", %{})

    assert {:ok, 0, %{"unit" => "days", "never_ran" => false}} =
             Metrics.fetch("logbook.upkeep_age_days", %{"agent" => "lethe"})

    Mcp.Repos.Logbook.query!(
      "UPDATE logbook_upkeep_runs SET created_at = datetime('now', '-5 days')"
    )

    assert {:ok, 5, %{"never_ran" => false}} =
             Metrics.fetch("logbook.upkeep_age_days", %{agent: "lethe"})

    # A run of another agent is not this agent's heartbeat.
    Mcp.Logbook.write("mneme", "heartbeat")

    assert {:ok, 0, %{"never_ran" => true}} =
             Metrics.fetch("logbook.upkeep_age_days", %{agent: "mneme"})
  end

  test "logbook.upkeep_pending sums the three worklist categories of one agent" do
    assert {:no_value, msg} = Metrics.fetch("logbook.upkeep_pending", %{agent: "lethe"})
    assert msg =~ "lethe has no logbook entries"

    Mcp.Logbook.write("lethe", "open question: which archive format")
    Mcp.Logbook.write("lethe", "correction: the archive is weekly, not daily")
    last = Mcp.Logbook.write("lethe", "archived the week")
    Mcp.Logbook.write("mneme", "correction: unrelated to the other agent")
    backdate_entries("lethe", 9)

    assert {:ok, 5,
            %{
              "unit" => "items",
              "corrections" => 1,
              "open_questions" => 1,
              "state_entries" => 3
            }} = Metrics.fetch("logbook.upkeep_pending", %{agent: "lethe"})

    assert {:ok, _} =
             Mcp.Logbook.Upkeep.report("lethe", %{covered_through_entry_id: last["id"]})

    assert {:ok, 2, %{"state_entries" => 0}} =
             Metrics.fetch("logbook.upkeep_pending", %{agent: "lethe"})
  end

  test "the upkeep metrics require a canonical agent" do
    for metric <- ~w(logbook.upkeep_age_days logbook.upkeep_pending) do
      assert %{"cost" => "local", "args" => [%{"name" => "agent", "required" => true}]} =
               Metrics.get(metric)

      assert {:error, msg} = Metrics.fetch(metric, %{})
      assert msg =~ "agent is required"

      assert {:error, msg} = Metrics.fetch(metric, %{agent: "Not A Slug"})
      assert msg =~ "agent must be"

      rule = %{
        name: "upkeep-#{System.unique_integer([:positive])}",
        kind: "condition",
        metric: metric,
        op: "gte",
        threshold: "3",
        action: "echo",
        payload_template: "{{agent}}: {{value}} {{unit}}"
      }

      assert {:error, msg} = Triggers.create(rule)
      assert msg =~ "needs args: agent"

      assert {:ok, t} = Triggers.create(Map.put(rule, :metric_args, %{"agent" => "lethe"}))
      assert t["metric_args"] == %{"agent" => "lethe"}
      # Local metrics have no poll-interval floor.
      assert {:ok, _} = Triggers.update(t["id"], %{poll_interval_minutes: 5})
    end

    assert Metrics.get("logbook.upkeep_age_days")["fields"] == ~w(unit never_ran)

    assert Metrics.get("logbook.upkeep_pending")["fields"] ==
             ~w(unit corrections open_questions state_entries)
  end

  test "an upkeep age rule fires with never_ran in its payload" do
    Mcp.Logbook.write("lethe", "heartbeat")
    backdate_entries("lethe", 8)

    {:ok, t} =
      Triggers.create(%{
        name: "upkeep-stale",
        kind: "condition",
        metric: "logbook.upkeep_age_days",
        metric_args: %{"agent" => "lethe"},
        op: "gte",
        threshold: "7",
        poll_interval_minutes: 60,
        action: "echo",
        payload_template: "{{agent}} {{value}} {{unit}} never_ran={{never_ran}}"
      })

    assert :ok = Triggers.evaluate_condition(t["id"])
    assert {:ok, %{"last_value" => "8", "state" => "firing"}} = Triggers.get(t["id"])

    assert [%{"subject" => "lethe", "snapshot" => snapshot, "detail" => detail}] =
             Triggers.history(t["id"], 5)

    assert detail == "lethe 8 days never_ran=true"
    assert %{"agent" => "lethe", "value" => "8", "unit" => "days", "never_ran" => true} = snapshot
  end
end
