defmodule Mcp.HealthToolsTest do
  @moduledoc "Tool-wrapper (execute/2) coverage for the health read/write tools."
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers
  alias Mcp.Tools

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Health, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "activity upsert (derives local_date) -> get -> delete round-trip" do
    assert {:ok, %{"operation" => "inserted", "local_date" => "2026-06-15"} = a} =
             call_tool(Tools.HealthUpsertActivity, %{
               source: "manual",
               source_event_id: "w1",
               started_at: "2026-06-15T08:00:00Z",
               ended_at: "2026-06-15T09:00:00Z",
               activity_kind: "strength",
               active_kcal: 300
             })

    id = a["id"]

    assert {:ok, %{"rows" => rows}} =
             call_tool(Tools.HealthGetActivityEvents, %{from: "2026-06-15", to: "2026-06-15"})

    assert Enum.any?(rows, &(&1["id"] == id and &1["activity_kind"] == "strength"))

    assert {:ok, %{"dry_run" => true, "row" => %{"id" => ^id}}} =
             call_tool(Tools.HealthDeleteActivity, %{id: id})

    assert {:ok, %{"deleted" => true}} =
             call_tool(Tools.HealthDeleteActivity, %{id: id, confirm: true})

    assert {:ok, %{"count" => 0}} =
             call_tool(Tools.HealthGetActivityEvents, %{from: "2026-06-15", to: "2026-06-15"})
  end

  test "biometric_daily upsert (default source_event_id) -> get -> delete round-trip" do
    assert {:ok, %{"operation" => "inserted"} = b} =
             call_tool(Tools.HealthUpsertBiometricDaily, %{
               source: "manual",
               local_date: "2026-06-15",
               recovery_score: 72,
               rhr_bpm: 52.0
             })

    id = b["id"]

    assert {:ok, %{"rows" => rows}} =
             call_tool(Tools.HealthGetBiometricDaily, %{from: "2026-06-15", to: "2026-06-15"})

    assert Enum.any?(rows, &(&1["id"] == id and &1["recovery_score"] == 72))

    assert {:ok, %{"dry_run" => true}} =
             call_tool(Tools.HealthDeleteBiometricDaily, %{id: id})

    assert {:ok, %{"deleted" => true}} =
             call_tool(Tools.HealthDeleteBiometricDaily, %{id: id, confirm: true})

    assert {:ok, %{"count" => 0}} =
             call_tool(Tools.HealthGetBiometricDaily, %{from: "2026-06-15", to: "2026-06-15"})
  end

  test "biometric writes preserve valid bounded sources and reject oversized or unsafe sources" do
    valid_source = String.duplicate("a", 70) <> ".v2:ok_1-"

    assert byte_size(valid_source) == 79

    assert {:ok, %{"operation" => "inserted"}} =
             call_tool(Tools.HealthUpsertBiometricDaily, %{
               source: valid_source,
               local_date: "2026-06-15",
               sleep_minutes: 420
             })

    assert {:ok, %{"rows" => [%{"source" => ^valid_source}]}} =
             call_tool(Tools.HealthGetBiometricDaily, %{
               from: "2026-06-15",
               to: "2026-06-15"
             })

    for invalid_source <- [String.duplicate("x", 65_536), "unsafe/source", "WHOOP"] do
      assert {:error, message} =
               call_tool(Tools.HealthUpsertBiometricDaily, %{
                 source: invalid_source,
                 local_date: "2026-06-16",
                 sleep_minutes: 420
               })

      assert message =~ "invalid_biometric_source"
      refute message =~ invalid_source
    end

    assert {:ok, %{"count" => 0}} =
             call_tool(Tools.HealthGetBiometricDaily, %{
               from: "2026-06-16",
               to: "2026-06-16"
             })
  end

  test "body_composition upsert -> get(latest) -> delete round-trip" do
    assert {:ok, %{"operation" => "inserted"} = bc} =
             call_tool(Tools.HealthUpsertBodyComposition, %{
               source: "manual",
               source_event_id: "bc1",
               measured_at: "2026-06-15T07:00:00Z",
               weight_kg: 80.0,
               body_fat_pct: 18.0
             })

    id = bc["id"]

    assert {:ok, %{"rows" => rows}} = call_tool(Tools.HealthGetBodyComposition, %{latest: true})
    assert Enum.any?(rows, &(&1["id"] == id and &1["weight_kg"] == 80.0))

    assert {:ok, %{"dry_run" => true}} =
             call_tool(Tools.HealthDeleteBodyComposition, %{id: id})

    assert {:ok, %{"deleted" => true}} =
             call_tool(Tools.HealthDeleteBodyComposition, %{id: id, confirm: true})

    assert {:ok, %{"count" => 0}} = call_tool(Tools.HealthGetBodyComposition, %{latest: true})
  end

  test "vital_measurement upsert -> get -> delete round-trip" do
    assert {:ok, %{"operation" => "inserted"} = v} =
             call_tool(Tools.HealthUpsertVitalMeasurement, %{
               source: "manual",
               source_event_id: "v1",
               measured_at: "2026-06-15T07:00:00Z",
               kind: "blood_pressure",
               systolic_mmhg: 120,
               diastolic_mmhg: 80
             })

    id = v["id"]

    assert {:ok, %{"rows" => rows}} =
             call_tool(Tools.HealthGetVitalMeasurements, %{kind: "blood_pressure"})

    assert Enum.any?(rows, &(&1["id"] == id and &1["kind"] == "blood_pressure"))

    assert {:ok, %{"dry_run" => true}} =
             call_tool(Tools.HealthDeleteVitalMeasurement, %{id: id})

    assert {:ok, %{"deleted" => true}} =
             call_tool(Tools.HealthDeleteVitalMeasurement, %{id: id, confirm: true})

    assert {:ok, %{"count" => 0}} =
             call_tool(Tools.HealthGetVitalMeasurements, %{kind: "blood_pressure"})
  end

  test "blood_panel upsert -> panels/markers reads -> cascade delete round-trip" do
    assert {:ok,
            %{"operation" => "inserted", "markers_count" => 2, "flagged" => ["ferritin"]} = bp} =
             call_tool(Tools.HealthUpsertBloodPanel, %{
               source: "manual",
               source_event_id: "lab1",
               sampled_at: "2026-06-01T07:00:00Z",
               lab: "Example Lab",
               markers: [
                 %{"marker" => "vitamin_d", "value" => 38, "unit" => "ng/mL", "flag" => "normal"},
                 %{"marker" => "ferritin", "value" => 15, "unit" => "ng/mL", "flag" => "low"}
               ]
             })

    pid = bp["panel_id"]

    assert {:ok, %{"panels" => panels}} =
             call_tool(Tools.HealthGetBloodPanels, %{with_markers: true})

    panel = Enum.find(panels, &(&1["id"] == pid))
    assert length(panel["markers"]) == 2

    assert {:ok, %{"markers" => listed}} = call_tool(Tools.HealthListMarkers, %{})
    assert listed |> Enum.map(& &1["marker"]) |> Enum.sort() == ["ferritin", "vitamin_d"]

    assert {:ok, %{"rows" => trend}} =
             call_tool(Tools.HealthGetBloodMarkers, %{marker: "ferritin"})

    assert [%{"marker" => "ferritin", "value" => 15.0, "lab" => "Example Lab"}] = trend

    assert {:ok, %{"dry_run" => true, "markers_count" => 2}} =
             call_tool(Tools.HealthDeleteBloodPanel, %{id: pid})

    assert {:ok, %{"deleted" => true, "markers_deleted" => 2}} =
             call_tool(Tools.HealthDeleteBloodPanel, %{id: pid, confirm: true})

    assert {:ok, %{"count" => 0, "panels" => []}} = call_tool(Tools.HealthGetBloodPanels, %{})
    assert {:ok, %{"markers" => []}} = call_tool(Tools.HealthListMarkers, %{})
  end

  test "provider-managed compatibility sources are read-only through generic tools" do
    provider_writes = [
      {Tools.HealthUpsertActivity,
       %{
         source: "whoop",
         source_event_id: "owned-activity",
         started_at: "2026-06-15T08:00:00Z",
         ended_at: "2026-06-15T09:00:00Z",
         activity_kind: "strength"
       }},
      {Tools.HealthUpsertBiometricDaily,
       %{source: "whoop", local_date: "2026-06-15", recovery_score: 72}},
      {Tools.HealthUpsertBodyComposition,
       %{
         source: "withings",
         source_event_id: "owned-body",
         measured_at: "2026-06-15T07:00:00Z",
         weight_kg: 80.0
       }},
      {Tools.HealthUpsertVitalMeasurement,
       %{
         source: "withings",
         source_event_id: "owned-vital",
         measured_at: "2026-06-15T07:00:00Z",
         kind: "spo2",
         spo2_pct: 98
       }}
    ]

    for {tool, params} <- provider_writes do
      assert {:error, message} = call_tool(tool, params)
      assert message =~ "provider_managed_source"
    end

    %{"id" => id} =
      Mcp.Health.upsert_body_composition(
        %{
          "source" => "withings",
          "source_event_id" => "provider-seeded-body",
          "measured_at" => "2026-06-15T07:00:00Z",
          "weight_kg" => 80.0
        },
        provider_compatibility: true
      )

    assert {:ok, %{"dry_run" => true}} =
             call_tool(Tools.HealthDeleteBodyComposition, %{id: id})

    assert {:error, message} =
             call_tool(Tools.HealthDeleteBodyComposition, %{id: id, confirm: true})

    assert message =~ "provider_managed_source"

    assert [%{"id" => ^id}] = Mcp.Health.get_body_composition(%{"source" => "withings"})
  end

  test "delete tools return a not_found error envelope for an unknown id" do
    for mod <- [
          Tools.HealthDeleteActivity,
          Tools.HealthDeleteBiometricDaily,
          Tools.HealthDeleteBodyComposition,
          Tools.HealthDeleteVitalMeasurement,
          Tools.HealthDeleteBloodPanel
        ] do
      assert {:error, msg} = call_tool(mod, %{id: 999_999, confirm: true})
      assert msg =~ "not_found"
    end
  end

  test "get_daily_summary aggregates activity + biometric and flags missing" do
    call_tool(Tools.HealthUpsertActivity, %{
      source: "manual",
      source_event_id: "w1",
      started_at: "2026-06-15T08:00:00Z",
      ended_at: "2026-06-15T09:00:00Z",
      activity_kind: "strength",
      active_kcal: 300
    })

    call_tool(Tools.HealthUpsertBiometricDaily, %{
      source: "manual",
      local_date: "2026-06-15",
      recovery_score: 72
    })

    assert {:ok, summary} = call_tool(Tools.HealthGetDailySummary, %{date: "2026-06-15"})
    assert summary["date"] == "2026-06-15"
    assert summary["activity"]["event_count"] == 1
    assert summary["activity"]["by_kind"]["strength"]["active_kcal"] == 300
    assert summary["biometric"]["recovery_score"] == 72
    assert summary["missing"] == []

    assert {:ok, empty} = call_tool(Tools.HealthGetDailySummary, %{date: "2000-01-01"})
    assert Enum.sort(empty["missing"]) == ["activity", "biometric"]

    assert {:ok, today} = call_tool(Tools.HealthGetDailySummary, %{})
    assert "activity" in today["missing"]
  end

  test "list_sources / list_markers / health_check diagnostics via tools" do
    call_tool(Tools.HealthUpsertActivity, %{
      source: "manual",
      source_event_id: "w1",
      started_at: "2026-06-15T08:00:00Z",
      ended_at: "2026-06-15T09:00:00Z",
      activity_kind: "strength"
    })

    assert {:ok, %{"counts" => %{"activity_events" => ae}}} =
             call_tool(Tools.HealthListSources, %{})

    assert Enum.any?(ae, &(&1["source"] == "manual"))

    assert {:ok, %{"markers" => []}} = call_tool(Tools.HealthListMarkers, %{})

    assert {:ok, %{"status" => "ok", "tables" => tables, "local_tz" => tz}} =
             call_tool(Tools.HealthHealthCheck, %{})

    assert is_integer(tables) and tables > 0
    assert is_binary(tz)
  end

  test "whoop diagnostics fail closed without tokens" do
    assert {:ok, status} = call_tool(Tools.HealthWhoopOauthStatus, %{})
    assert status["connected"] == false

    assert {:error, msg} = call_tool(Tools.HealthWhoopForceSync, %{})
    assert msg =~ "not"

    assert {:ok, %{"unmapped" => []}} = call_tool(Tools.HealthWhoopUnmappedSports, %{})
  end

  test "withings diagnostics fail closed without tokens" do
    assert {:ok, status} = call_tool(Tools.HealthWithingsOauthStatus, %{})
    assert status["connected"] == false

    assert {:error, msg} = call_tool(Tools.HealthWithingsForceSync, %{})
    assert msg =~ "not"
  end
end
