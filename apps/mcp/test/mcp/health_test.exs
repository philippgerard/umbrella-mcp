defmodule Mcp.HealthTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Health, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "local_date is computed in Europe/Berlin" do
    # 08:00 UTC on 2026-06-15 is 10:00 CEST same day
    assert Mcp.Health.local_date("2026-06-15T08:00:00Z") == "2026-06-15"
    # 23:30 UTC on 2026-06-15 is 01:30 CEST on the 16th
    assert Mcp.Health.local_date("2026-06-15T23:30:00Z") == "2026-06-16"
  end

  test "activity upsert is idempotent; daily_summary aggregates activity + biometric" do
    assert %{"operation" => "inserted", "local_date" => "2026-06-15"} =
             Mcp.Health.upsert_activity(%{
               "source" => "manual",
               "source_event_id" => "w1",
               "started_at" => "2026-06-15T08:00:00Z",
               "ended_at" => "2026-06-15T09:00:00Z",
               "activity_kind" => "strength",
               "active_kcal" => 300
             })

    assert %{"operation" => "updated"} =
             Mcp.Health.upsert_activity(%{
               "source" => "manual",
               "source_event_id" => "w1",
               "started_at" => "2026-06-15T08:00:00Z",
               "ended_at" => "2026-06-15T09:30:00Z",
               "activity_kind" => "strength",
               "active_kcal" => 350
             })

    assert %{"operation" => "inserted"} =
             Mcp.Health.upsert_biometric_daily(%{
               "source" => "manual",
               "local_date" => "2026-06-15",
               "recovery_score" => 72,
               "rhr_bpm" => 52.0
             })

    summary = Mcp.Health.daily_summary("2026-06-15")
    assert summary["date"] == "2026-06-15"
    assert summary["activity"]["event_count"] == 1
    assert summary["activity"]["by_kind"]["strength"]["active_kcal"] == 350
    assert summary["activity"]["by_kind"]["strength"]["minutes"] == 90
    assert summary["biometric"]["recovery_score"] == 72
    assert summary["missing"] == []

    # empty day -> both missing
    assert Mcp.Health.daily_summary("2000-01-01")["missing"] |> Enum.sort() == [
             "activity",
             "biometric"
           ]
  end

  test "blood panel upsert (replace markers), marker trend, cascade delete" do
    res =
      Mcp.Health.upsert_blood_panel(%{
        "source" => "manual",
        "source_event_id" => "lab1",
        "sampled_at" => "2026-06-01T07:00:00Z",
        "lab" => "Example Lab",
        "markers" => [
          %{"marker" => "vitamin_d", "value" => 38, "unit" => "ng/mL", "flag" => "normal"},
          %{"marker" => "ferritin", "value" => 15, "unit" => "ng/mL", "flag" => "low"}
        ]
      })

    assert res["operation"] == "inserted"
    assert res["markers_count"] == 2
    assert res["flagged"] == ["ferritin"]
    panel_id = res["panel_id"]

    # marker trend joins panel metadata
    markers = Mcp.Health.get_blood_markers(%{"marker" => "ferritin"})
    assert [%{"marker" => "ferritin", "value" => 15.0, "lab" => "Example Lab"}] = markers

    # re-upsert replaces markers (1 instead of 2)
    res2 =
      Mcp.Health.upsert_blood_panel(%{
        "source" => "manual",
        "source_event_id" => "lab1",
        "markers" => [%{"marker" => "vitamin_d", "value" => 40, "unit" => "ng/mL"}]
      })

    assert res2["operation"] == "updated"
    assert Mcp.Health.list_markers() |> Enum.map(& &1["marker"]) |> Enum.sort() == ["vitamin_d"]

    # cascade delete: dry-run then confirm
    assert {:ok, %{"dry_run" => true, "markers_count" => 1}} =
             Mcp.Health.delete_blood_panel(panel_id, false)

    assert {:ok, %{"deleted" => true, "markers_deleted" => 1}} =
             Mcp.Health.delete_blood_panel(panel_id, true)

    assert Mcp.Health.get_blood_panels(%{}) == []
  end

  test "shape_list strips raw_payload + bookkeeping and drops nulls" do
    Mcp.Health.upsert_body_composition(%{
      "source" => "manual",
      "source_event_id" => "bc1",
      "measured_at" => "2026-06-15T07:00:00Z",
      "weight_kg" => 80.0,
      "raw_payload" => %{"big" => "blob"}
    })

    [row] =
      Mcp.Health.get_body_composition(%{"latest" => true})
      |> Mcp.Health.shape_list(%{})
      |> Map.fetch!("rows")

    refute Map.has_key?(row, "raw_payload")
    refute Map.has_key?(row, "created_at")
    # null -> dropped
    refute Map.has_key?(row, "body_fat_pct")
    assert row["weight_kg"] == 80.0
  end
end
