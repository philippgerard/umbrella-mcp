defmodule Mcp.Health.WhoopRevisionIdentityTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.Whoop.Normalizer
  alias Mcp.Repos.Health, as: Repo

  @connection_id "account:whoop-revision-identity-test"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "timezone-sensitive envelopes receive distinct idempotency receipts and revisions" do
    workout = %{
      "id" => "timezone-workout",
      "sport_name" => "running",
      "start" => "2026-06-20T00:30:00Z",
      "end" => "2026-06-20T01:30:00Z",
      "score_state" => "SCORED",
      "score" => %{
        "strain" => 10.0,
        "kilojoule" => 418.4,
        "percent_recorded" => 100
      }
    }

    assert {:ok, berlin} =
             Normalizer.ingest_workout(workout, "Europe/Berlin",
               connection_id: @connection_id,
               projection_mode: "recovery_backfill"
             )

    assert {:ok, los_angeles} =
             Normalizer.ingest_workout(workout, "America/Los_Angeles",
               connection_id: @connection_id,
               projection_mode: "recovery_backfill"
             )

    refute berlin["id"] == los_angeles["id"]
    refute berlin["idempotency_key"] == los_angeles["idempotency_key"]

    assert [[1, "2026-06-20", "Europe/Berlin", 0], [2, "2026-06-19", "America/Los_Angeles", 1]] =
             query!("""
             SELECT revision, local_date, timezone, is_current
             FROM health_source_objects
             WHERE resource_kind = 'whoop.workout'
             ORDER BY revision
             """)

    assert {:ok, %{"id" => duplicate_id, "operation" => "duplicate"}} =
             Normalizer.ingest_workout(workout, "America/Los_Angeles",
               connection_id: @connection_id,
               projection_mode: "recovery_backfill"
             )

    assert duplicate_id == los_angeles["id"]
  end

  test "a joined sleep wake-day correction allocates a new cycle revision" do
    cycle = %{
      "id" => 99_100,
      "start" => "2026-06-19T21:00:00Z",
      "end" => nil,
      "score_state" => "SCORED",
      "score" => %{"strain" => 5.0, "kilojoule" => 418.4}
    }

    recovery = %{
      "cycle_id" => 99_100,
      "sleep_id" => "wake-day-correction",
      "score_state" => "SCORED",
      "score" => %{
        "recovery_score" => 50,
        "hrv_rmssd_milli" => 40.0,
        "resting_heart_rate" => 55
      }
    }

    sleep = %{
      "id" => "wake-day-correction",
      "start" => "2026-06-20T21:00:00Z",
      "end" => "2026-06-21T05:00:00Z",
      "nap" => false,
      "score_state" => "SCORED",
      "score" => %{
        "sleep_efficiency_percentage" => 90.0,
        "stage_summary" => %{
          "total_in_bed_time_milli" => 28_800_000,
          "total_light_sleep_time_milli" => 10_000_000,
          "total_slow_wave_sleep_time_milli" => 5_000_000,
          "total_rem_sleep_time_milli" => 5_000_000
        }
      }
    }

    opts = [
      connection_id: @connection_id,
      projection_mode: "recovery_backfill"
    ]

    assert {:ok, _fallback_receipt} =
             Normalizer.ingest_cycle_group(cycle, nil, nil, "Europe/Berlin", opts)

    assert {:ok, corrected_receipt} =
             Normalizer.ingest_cycle_group(cycle, recovery, sleep, "Europe/Berlin", opts)

    assert [[1, "2026-06-20", "superseded", 0], [2, "2026-06-21", "projected", 1]] =
             query!("""
             SELECT revision, local_date, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'whoop.cycle'
             ORDER BY revision
             """)

    assert [[3]] =
             query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")

    assert {:ok, %{"id" => duplicate_id, "operation" => "duplicate"}} =
             Normalizer.ingest_cycle_group(cycle, recovery, sleep, "Europe/Berlin", opts)

    assert duplicate_id == corrected_receipt["id"]
  end

  defp query!(sql), do: Repo.query!(sql, []).rows
end
