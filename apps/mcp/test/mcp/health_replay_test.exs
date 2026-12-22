defmodule Mcp.HealthReplayTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.Replay
  alias Mcp.Health.Replay.Runtime

  @as_of ~U[2026-08-01 12:00:00Z]
  @tz "Europe/Berlin"

  setup do
    owners =
      for repo <- [
            Mcp.Repos.Health,
            Mcp.Repos.Food,
            Mcp.Repos.Mood,
            Mcp.Repos.Music,
            Mcp.Repos.Environment,
            Mcp.Repos.Triggers
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_emits = Application.get_env(:mcp, :trigger_emits)

    on_exit(fn ->
      restore_env(:trigger_emits, previous_emits)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "both legacy backfills preserve every derived consumer and become stable no-ops" do
    seed_whoop_legacy_rows()
    seed_withings_legacy_rows()

    compatibility_before = Replay.compatibility_digest()
    foundation_before = Replay.foundation_digest()
    assert {:ok, baseline} = Replay.capture(@as_of, tz: @tz)
    Application.put_env(:mcp, :trigger_emits, :disabled)

    assert {:ok,
            %{
              backfills: %{
                "whoop" => %{
                  "status" => "complete",
                  "operation" => "backfilled",
                  "processed_count" => 2
                },
                "withings" => %{
                  "status" => "complete",
                  "operation" => "backfilled",
                  "processed_count" => 2
                }
              },
              events: %{"event_count" => 0},
              manifest: candidate
            }} =
             Runtime.__test_candidate_round__(
               %{"fixture" => "cross-domain-replay"},
               @as_of,
               @tz
             )

    assert Application.get_env(:mcp, :trigger_emits) == :disabled

    assert compatibility_before == Replay.compatibility_digest()
    refute foundation_before == Replay.foundation_digest()
    assert %{"compatible" => true} = Replay.compare(baseline, candidate)

    foundation_after = Replay.foundation_digest()

    for _attempt <- 1..2 do
      assert {:ok,
              %{
                backfills: %{
                  "whoop" => %{"operation" => "noop", "processed_count" => 2},
                  "withings" => %{"operation" => "noop", "processed_count" => 2}
                },
                events: %{"event_count" => 0},
                manifest: no_op_candidate
              }} =
               Runtime.__test_candidate_round__(
                 %{"fixture" => "cross-domain-replay"},
                 @as_of,
                 @tz
               )

      assert foundation_after == Replay.foundation_digest()
      assert compatibility_before == Replay.compatibility_digest()
      assert candidate == no_op_candidate
      assert Application.get_env(:mcp, :trigger_emits) == :disabled
    end

    assert {:ok, no_op_candidate} = Replay.capture(@as_of, tz: @tz)
    assert candidate == no_op_candidate
    assert %{"compatible" => true} = Replay.compare(candidate, no_op_candidate)

    assert %{
             "integrity_ok" => true,
             "foreign_key_violations" => 0,
             "failed_batches" => 0,
             "unmaterialized_current_objects" => 0
           } = Replay.integrity_report()

    assert %{
             "valid" => true,
             "invalid_observations" => 0,
             "invalid_assessments" => 0,
             "invalid_sessions" => 0,
             "invalid_daily_projections" => 0,
             "hrv_method_violations" => 0
           } = Replay.semantic_report()
  end

  test "legacy WHOOP replay fails closed when evidence belongs to multiple accounts" do
    for {id, user_id} <- [{"first", 10_129}, {"second", 20_999}] do
      raw =
        workout()
        |> Map.put("id", id)
        |> Map.put("user_id", user_id)

      assert %{} =
               Mcp.Health.upsert_activity(
                 %{
                   "source" => "whoop",
                   "source_event_id" => "whoop-workout-#{id}",
                   "started_at" => raw["start"],
                   "ended_at" => raw["end"],
                   "local_date" => "2026-06-20",
                   "activity_kind" => "cardio_intense",
                   "active_kcal" => 500.0,
                   "intensity" => 16.0 / 21,
                   "raw_payload" => raw
                 },
                 provider_compatibility: true
               )
    end

    assert {:error, %{"code" => "ambiguous_replay_identity"}} =
             Replay.run_backfills("ambiguous-whoop-replay", tz: @tz)

    assert %{rows: [[0]]} =
             Mcp.Repos.Health.query!("SELECT COUNT(*) FROM health_source_instances", [])

    assert %{rows: [[0]]} =
             Mcp.Repos.Health.query!("SELECT COUNT(*) FROM health_provider_backfills", [])
  end

  test "the published manifest is bounded and a changed consumer digest fails closed" do
    assert {:ok, manifest} = Replay.capture(@as_of, tz: @tz)
    public = Replay.public_manifest(manifest)
    encoded = Jason.encode!(public)

    assert public["schema_version"] == 1
    refute String.contains?(encoded, "digest")
    refute String.contains?(encoded, "account:")
    refute String.contains?(encoded, "/")
    refute String.contains?(encoded, "2026-")

    changed = put_in(manifest, ["components", "timeline", "digest"], String.duplicate("0", 64))

    assert %{
             "compatible" => false,
             "checks" => %{"timeline" => false}
           } = Replay.compare(manifest, changed)

    assert %{"compatible" => false} = Replay.compare(manifest, %{})
  end

  test "Inspector interpretation atoms are normalized before canonical hashing" do
    row = %Mcp.Inspector.Row{
      id: "opaque-id",
      values: %{"local_date" => "2026-06-20"},
      interpretations: %{
        "local_date" => %{encoding: :date, label: "Local date", value: "20 Jun 2026"}
      }
    }

    assert %{
             "id" => "opaque-id",
             "interpretations" => %{
               "local_date" => %{
                 "encoding" => "date",
                 "label" => "Local date",
                 "value" => "20 Jun 2026"
               }
             }
           } = canonical = Replay.canonical_inspector_row(row)

    assert byte_size(Mcp.Health.CanonicalHash.sha256(canonical)) == 64
  end

  test "the replay-only Timeline read is exactly the health portion of the public day view" do
    assert %{} = seed_activity()
    date = ~D[2026-06-20]

    assert {:ok, health_rows} = Mcp.Timeline.health_day(date)
    assert health_rows == Mcp.Timeline.day(date)["sources"]["health"]
  end

  test "integrity treats tombstones as materialized and the schema rejects accepted current evidence" do
    assert {:ok, _} =
             Mcp.Health.Whoop.Normalizer.ingest_workout(workout(), @tz,
               connection_id: "account:replay-integrity"
             )

    Mcp.Repos.Health.query!(
      "UPDATE health_source_objects SET projection_state = 'tombstoned' WHERE is_current = 1",
      []
    )

    assert %{"unmaterialized_current_objects" => 0} = Replay.integrity_report()

    assert_raise Exqlite.Error, ~r/CHECK constraint failed/, fn ->
      Mcp.Repos.Health.query!(
        "UPDATE health_source_objects SET projection_state = 'accepted' WHERE is_current = 1",
        []
      )
    end

    assert %{"unmaterialized_current_objects" => 0} = Replay.integrity_report()
  end

  test "semantic audit catches an RMSSD observation relabeled as SDNN" do
    assert {:ok, _} =
             Mcp.Health.Whoop.Normalizer.ingest_cycle_group(
               cycle(),
               recovery(),
               sleep(),
               @tz,
               connection_id: "account:replay-semantic-audit"
             )

    assert %{"valid" => true, "hrv_method_violations" => 0} = Replay.semantic_report()

    Mcp.Repos.Health.query!(
      "UPDATE health_observations SET method = 'sdnn' WHERE metric_id = 'hrv.rmssd'",
      []
    )

    assert %{
             "valid" => false,
             "invalid_observations" => 1,
             "hrv_method_violations" => 1
           } = Replay.semantic_report()
  end

  test "semantic audit applies the source timezone to sleep-day sessions" do
    assert {:ok, _} =
             Mcp.Health.Whoop.Normalizer.ingest_cycle_group(
               cycle(),
               recovery(),
               sleep(),
               @tz,
               connection_id: "account:replay-sleep-day-audit"
             )

    assert %{"valid" => true, "invalid_sessions" => 0} = Replay.semantic_report()

    Mcp.Repos.Health.query!(
      """
      UPDATE health_sessions
      SET local_date = '2026-06-19'
      WHERE session_kind = 'sleep' AND time_semantics = 'sleep_day'
      """,
      []
    )

    assert %{"valid" => false, "invalid_sessions" => 1} = Replay.semantic_report()
  end

  defp seed_whoop_legacy_rows do
    legacy_workout = Map.put(workout(), "user_id", 10_129)

    assert %{} =
             Mcp.Health.upsert_activity(
               %{
                 "source" => "whoop",
                 "source_event_id" => "whoop-workout-w1",
                 "started_at" => legacy_workout["start"],
                 "ended_at" => legacy_workout["end"],
                 "local_date" => "2026-06-20",
                 "activity_kind" => "cardio_intense",
                 "active_kcal" => 500.0,
                 "intensity" => 16.0 / 21,
                 "raw_payload" => legacy_workout
               },
               provider_compatibility: true
             )

    legacy_cycle = Map.put(cycle(), "user_id", 10_129)
    legacy_recovery = Map.put(recovery(), "user_id", 10_129)
    legacy_sleep = Map.put(sleep(), "user_id", 10_129)

    assert %{} =
             Mcp.Health.upsert_biometric_daily(
               %{
                 "source" => "whoop",
                 "source_event_id" => "whoop-cycle-100",
                 "local_date" => "2026-06-20",
                 "recovery_score" => 65,
                 "hrv_rmssd_ms" => 45.0,
                 "rhr_bpm" => 52,
                 "sleep_minutes" => 450,
                 "sleep_efficiency" => 0.91,
                 "strain" => 12.0,
                 "total_kcal_24h" => 2000.0,
                 "raw_payload" => %{
                   "cycle" => legacy_cycle,
                   "recovery" => legacy_recovery,
                   "sleep" => legacy_sleep
                 }
               },
               suppress_events: true,
               provider_compatibility: true
             )
  end

  defp seed_withings_legacy_rows do
    group = withings_measure_group()

    assert %{} =
             Mcp.Health.upsert_body_composition(
               %{
                 "source" => "withings",
                 "source_event_id" => "withings-grp-70",
                 "measured_at" => "2026-06-20T07:00:00Z",
                 "local_date" => "2026-06-20",
                 "weight_kg" => 72.5,
                 "body_fat_pct" => 18.0,
                 "raw_payload" => group
               },
               suppress_events: true,
               provider_compatibility: true
             )

    assert %{} =
             Mcp.Health.upsert_vital_measurement(
               %{
                 "source" => "withings",
                 "source_event_id" => "withings-grp-70-bp",
                 "measured_at" => "2026-06-20T07:00:00Z",
                 "local_date" => "2026-06-20",
                 "kind" => "blood_pressure",
                 "systolic_mmhg" => 120.0,
                 "diastolic_mmhg" => 80.0,
                 "pulse_rate_bpm" => 60.0,
                 "raw_payload" => group
               },
               provider_compatibility: true
             )

    summary = withings_sleep_summary()

    assert %{} =
             Mcp.Health.upsert_biometric_daily(
               %{
                 "source" => "withings",
                 "source_event_id" => "withings-sleep-70",
                 "local_date" => "2026-06-20",
                 "recovery_score" => 70,
                 "sleep_minutes" => 450,
                 "sleep_efficiency" => 0.92,
                 "raw_payload" => summary
               },
               suppress_events: true,
               provider_compatibility: true
             )
  end

  defp seed_activity do
    Mcp.Health.upsert_activity(%{
      "source" => "test",
      "source_event_id" => "timeline-replay-test",
      "started_at" => "2026-06-20T07:00:00Z",
      "ended_at" => "2026-06-20T08:00:00Z",
      "local_date" => "2026-06-20",
      "activity_kind" => "walking",
      "active_kcal" => 100.0
    })
  end

  defp workout do
    %{
      "id" => "w1",
      "sport_name" => "running",
      "start" => "2026-06-20T07:00:00Z",
      "end" => "2026-06-20T07:45:00Z",
      "score_state" => "SCORED",
      "score" => %{
        "strain" => 16.0,
        "kilojoule" => 2092.0,
        "distance_meter" => 8000.0,
        "average_heart_rate" => 150,
        "max_heart_rate" => 180,
        "percent_recorded" => 100
      }
    }
  end

  defp cycle do
    %{
      "id" => 100,
      "start" => "2026-06-19T21:30:00Z",
      "end" => "2026-06-20T21:00:00Z",
      "score_state" => "SCORED",
      "score" => %{
        "strain" => 12.0,
        "kilojoule" => 8368.0,
        "average_heart_rate" => 72,
        "max_heart_rate" => 180
      }
    }
  end

  defp recovery do
    %{
      "cycle_id" => 100,
      "sleep_id" => "s1",
      "score_state" => "SCORED",
      "score" => %{
        "recovery_score" => 65,
        "hrv_rmssd_milli" => 45.0,
        "resting_heart_rate" => 52,
        "spo2_percentage" => 97.0,
        "skin_temp_celsius" => 33.2
      }
    }
  end

  defp sleep do
    %{
      "id" => "s1",
      "score_state" => "SCORED",
      "start" => "2026-06-19T21:30:00Z",
      "end" => "2026-06-20T05:00:00Z",
      "nap" => false,
      "score" => %{
        "sleep_efficiency_percentage" => 91.0,
        "sleep_performance_percentage" => 88.0,
        "sleep_consistency_percentage" => 82.0,
        "respiratory_rate" => 14.0,
        "stage_summary" => %{
          "total_in_bed_time_milli" => 27_000_000,
          "total_light_sleep_time_milli" => 12_000_000,
          "total_slow_wave_sleep_time_milli" => 3_600_000,
          "total_rem_sleep_time_milli" => 5_400_000
        }
      }
    }
  end

  defp withings_measure_group do
    %{
      "grpid" => 70,
      "date" => unix!("2026-06-20T07:00:00Z"),
      "modified" => 1,
      "timezone" => @tz,
      "attrib" => 0,
      "model" => "Body Comp",
      "hash_deviceid" => "replay-device",
      "measures" => [
        %{"type" => 1, "value" => 72_500, "unit" => -3},
        %{"type" => 6, "value" => 180, "unit" => -1},
        %{"type" => 9, "value" => 80, "unit" => 0},
        %{"type" => 10, "value" => 120, "unit" => 0},
        %{"type" => 11, "value" => 60, "unit" => 0}
      ]
    }
  end

  defp withings_sleep_summary do
    %{
      "id" => 70,
      "date" => "2026-06-20",
      "modified" => 1,
      "timezone" => @tz,
      "startdate" => unix!("2026-06-19T21:30:00Z"),
      "enddate" => unix!("2026-06-20T05:00:00Z"),
      "completed" => true,
      "model" => 32,
      "hash_deviceid" => "replay-sleep-device",
      "data" => %{
        "total_sleep_time" => 27_000,
        "total_timeinbed" => 28_800,
        "sleep_efficiency" => 92,
        "hr_average" => 54,
        "sleep_score" => 70
      }
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)

  defp unix!(iso) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(iso)
    DateTime.to_unix(datetime)
  end
end
