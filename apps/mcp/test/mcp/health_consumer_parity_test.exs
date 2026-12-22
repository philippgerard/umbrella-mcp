defmodule Mcp.HealthConsumerParityTest do
  @moduledoc """
  Proves the bounded evidence reads did not change what the established
  compatibility-shaped consumers see.

  Apple Health writes only the provider-neutral foundation, so its evidence must
  stay invisible to every legacy consumer. That invisibility is exactly what
  prevents double counting: the moment a consumer could see both a legacy row and
  a normalized one for the same fact, an activity or weight total could be summed
  twice.
  """

  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @date "2026-08-02"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "Apple evidence never reaches the compatibility tables or their consumers" do
    baseline_summary = Mcp.Health.daily_summary(@date)
    assert {:ok, baseline_timeline} = Mcp.Timeline.health_day(~D[2026-08-02])

    ingest_apple_evidence()

    # The normalized foundation holds the evidence...
    assert {:ok, %{"observations" => [_ | _]}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "body.weight",
               from: @date,
               to: @date
             })

    assert {:ok, %{"sessions" => [_ | _]}} =
             call_tool(Tools.HealthGetSleepSessions, %{from: "2026-08-01", to: "2026-08-03"})

    # ...and the compatibility tables stay untouched.
    for table <- ~w(activity_events biometric_daily body_composition vital_measurements) do
      assert [[0]] = Repo.query!("SELECT COUNT(*) FROM #{table}").rows
    end

    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_legacy_projection_ownership").rows

    # Therefore the legacy consumers answer exactly as before.
    assert Mcp.Health.daily_summary(@date) == baseline_summary
    assert {:ok, ^baseline_timeline} = Mcp.Timeline.health_day(~D[2026-08-02])
  end

  test "a WHOOP-shaped compatibility projection is unaffected by Apple evidence for the same day" do
    assert {:ok, %{"status" => "projected"}} = Ingest.ingest_batch(whoop_cycle())

    baseline_summary = Mcp.Health.daily_summary(@date)
    assert {:ok, baseline_timeline} = Mcp.Timeline.health_day(~D[2026-08-02])
    # Whatever the compatibility lane materialized for WHOOP, Apple must not
    # change it.
    assert [[legacy_rows]] = Repo.query!("SELECT COUNT(*) FROM biometric_daily").rows

    ingest_apple_evidence()

    # Apple adds normalized evidence for the same date without adding a second
    # legacy row and without changing the resolved compatibility answer.
    assert [[^legacy_rows]] = Repo.query!("SELECT COUNT(*) FROM biometric_daily").rows
    assert Mcp.Health.daily_summary(@date) == baseline_summary
    assert {:ok, ^baseline_timeline} = Mcp.Timeline.health_day(~D[2026-08-02])

    # The WHOOP metric stays exactly one selected candidate; Apple contributes a
    # separate metric rather than a competing claim on the same one.
    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => selected}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "hrv.rmssd",
               from: @date,
               to: @date
             })

    assert selected["value"] == 71.0
    assert selected["source"]["connector"] == "whoop"

    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => apple}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "hrv.sdnn",
               from: @date,
               to: @date
             })

    assert apple["source"]["connector"] == "apple_health"
  end

  test "a provider measurement mirrored through HealthKit conflicts instead of being counted twice" do
    # The realistic shape: WHOOP syncs directly from its cloud, and the WHOOP app
    # also writes the same measurement into HealthKit, where the companion picks
    # it up under an opaque healthkit.* producer rather than the vendor name.
    assert {:ok, _} = Ingest.ingest_batch(whoop_cycle())

    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => apple_source(),
               "idempotency_key" => "healthkit-mirror",
               "schema_version" => 1,
               "objects" => [
                 %{
                   "resource_kind" => "apple_health.quantity_sample",
                   "external_id" => "healthkit-rmssd",
                   "revision" => 1,
                   "producer" => "healthkit.6f1e2a3b4c5d6e7f8091a2b3c4d5e6f7",
                   "device_id" => "",
                   "local_date" => @date,
                   "timezone" => "Europe/Berlin",
                   "time_semantics" => "instant",
                   "started_at" => "#{@date}T05:00:00Z",
                   "observations" => [
                     %{
                       "key" => "rmssd",
                       "metric_id" => "hrv.rmssd",
                       "method" => "rmssd",
                       "value" => 71.0,
                       "unit" => "ms",
                       "completeness" => "complete"
                     }
                   ]
                 }
               ]
             })

    # The aggregate read refuses to answer rather than summing or picking.
    assert {:ok, %{"days" => [day]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "hrv.rmssd",
               from: @date,
               to: @date
             })

    assert day["status"] == "conflict"
    refute Map.has_key?(day, "selected")
    assert Enum.map(day["candidates"], & &1["value"]) == [71.0, 71.0]
    refute Enum.any?(day["candidates"], &(&1["value"] == 142.0))

    assert day["candidates"] |> Enum.map(&get_in(&1, ["source", "producer"])) |> Enum.sort() ==
             ["healthkit.6f1e2a3b4c5d6e7f8091a2b3c4d5e6f7", "whoop"]

    # An exact source policy is the only way to get a value, and it yields one.
    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => selected}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "hrv.rmssd",
               from: @date,
               to: @date,
               producer: "whoop"
             })

    assert selected["value"] == 71.0

    # The evidence read enumerates both copies with distinct provenance. It is a
    # candidate list, not a verdict, so a caller must filter rather than sum.
    assert {:ok, %{"observations" => observations, "count" => 2}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "hrv.rmssd",
               from: @date,
               to: @date
             })

    assert observations |> Enum.map(&get_in(&1, ["source", "connector"])) |> Enum.sort() ==
             ["apple_health", "whoop"]

    assert {:ok, %{"observations" => [only], "count" => 1}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "hrv.rmssd",
               from: @date,
               to: @date,
               connector: "whoop"
             })

    assert only["value"] == 71.0
  end

  test "the intake status counts both connections without mixing their evidence" do
    assert {:ok, _} = Ingest.ingest_batch(whoop_cycle())
    ingest_apple_evidence()

    assert {:ok, %{"sources" => sources}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    by_connector = Map.new(sources, &{&1["connector"], &1})
    assert Map.has_key?(by_connector, "whoop")
    assert Map.has_key?(by_connector, "apple_health")

    whoop = by_connector["whoop"]
    apple = by_connector["apple_health"]

    assert whoop["projection"]["state"] == "complete"
    assert apple["projection"]["state"] == "complete"

    # Each connection reports only its own evidence.
    whoop_kinds = Enum.map(whoop["types"], & &1["resource_kind"])
    apple_kinds = Enum.map(apple["types"], & &1["resource_kind"])

    assert "whoop.cycle" in whoop_kinds
    refute Enum.any?(whoop_kinds, &String.starts_with?(&1, "apple_health."))
    assert Enum.all?(apple_kinds, &String.starts_with?(&1, "apple_health."))

    # Raw sleep evidence is visibly retained-but-uncomposed on the metric surface.
    sleep_type = Enum.find(apple["types"], &(&1["resource_kind"] == "apple_health.sleep_sample"))
    assert sleep_type["projection_note"] == "composed_into_derived_sleep_sessions"
    assert sleep_type["metrics"] == []
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp ingest_apple_evidence do
    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => apple_source(),
               "idempotency_key" => "apple-evidence",
               "schema_version" => 1,
               "objects" => [
                 %{
                   "resource_kind" => "apple_health.quantity_sample",
                   "external_id" => "apple-weight",
                   "revision" => 1,
                   "producer" => "apple",
                   "device_id" => "scale",
                   "local_date" => @date,
                   "timezone" => "Europe/Berlin",
                   "time_semantics" => "instant",
                   "started_at" => "#{@date}T06:00:00Z",
                   "observations" => [
                     %{
                       "key" => "weight",
                       "metric_id" => "body.weight",
                       "method" => "device_sample",
                       "value" => 74.2,
                       "unit" => "kg",
                       "completeness" => "complete"
                     }
                   ]
                 },
                 %{
                   "resource_kind" => "apple_health.quantity_sample",
                   "external_id" => "apple-sdnn",
                   "revision" => 1,
                   "producer" => "apple",
                   "device_id" => "watch",
                   "local_date" => @date,
                   "timezone" => "Europe/Berlin",
                   "time_semantics" => "instant",
                   "started_at" => "#{@date}T05:00:00Z",
                   "observations" => [
                     %{
                       "key" => "sdnn",
                       "metric_id" => "hrv.sdnn",
                       "method" => "sdnn",
                       "value" => 44.0,
                       "unit" => "ms",
                       "completeness" => "complete"
                     }
                   ]
                 },
                 %{
                   "resource_kind" => "apple_health.sleep_sample",
                   "external_id" => "apple-sleep",
                   "revision" => 1,
                   "producer" => "apple",
                   "device_id" => "watch",
                   "local_date" => "2026-08-01",
                   "timezone" => "Europe/Berlin",
                   "time_semantics" => "interval",
                   "started_at" => "2026-08-01T21:00:00Z",
                   "ended_at" => "2026-08-02T05:00:00Z",
                   "payload" => %{
                     "kind" => "sleep_sample",
                     "value" => "HKCategoryValueSleepAnalysisAsleepCore"
                   }
                 }
               ]
             })
  end

  defp whoop_cycle do
    %{
      "source" => %{
        "connector" => "whoop",
        "connection_id" => "whoop-parity-test",
        "transport_kind" => "cloud_pull"
      },
      "idempotency_key" => "whoop-cycle",
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "whoop.cycle",
          "external_id" => "cycle-1",
          "revision" => 1,
          "producer" => "whoop",
          "device_id" => "strap",
          "local_date" => @date,
          "time_semantics" => "physiological_cycle",
          "observations" => [
            %{
              "key" => "rmssd",
              "metric_id" => "hrv.rmssd",
              "method" => "rmssd",
              "value" => 71.0,
              "unit" => "ms",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp apple_source do
    %{
      "connector" => "apple_health",
      "connection_id" => "apple-parity-test",
      "transport_kind" => "device_push"
    }
  end
end
