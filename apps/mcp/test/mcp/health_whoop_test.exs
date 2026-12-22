defmodule Mcp.Health.WhoopTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Health.{Providers, Whoop}
  alias Mcp.Health.Whoop.{Mapping, WakeDate}
  alias Mcp.Repos.Health, as: Repo

  @tz "Europe/Berlin"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :whoop_profile_get, fn -> {:ok, %{"user_id" => 10_129}} end)

    on_exit(fn ->
      Application.delete_env(:mcp, :whoop_client_id)
      Application.delete_env(:mcp, :whoop_client_secret)
      Application.delete_env(:mcp, :whoop_api_get)
      Application.delete_env(:mcp, :whoop_profile_get)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)

    :ok
  end

  defp connect do
    {:ok, _} =
      Providers.save_tokens(:whoop, %{
        access_token: "AT",
        refresh_token: "RT",
        expires_at: System.system_time(:millisecond) + 3_600_000,
        scope: "read:recovery"
      })
  end

  defp stub_api(pages) do
    Application.put_env(:mcp, :whoop_api_get, fn url, _token ->
      page =
        cond do
          String.contains?(url, "/activity/workout") -> pages.workouts
          String.contains?(url, "/activity/sleep") -> pages.sleeps
          String.contains?(url, "/cycle") -> pages.cycles
          String.contains?(url, "/recovery") -> pages.recoveries
          true -> %{"records" => []}
        end

      {:ok, 200, Jason.encode!(page)}
    end)
  end

  describe "Mapping" do
    test "maps sport_name and refines cardio by strain" do
      assert Mapping.map_sport_name("running") == "cardio_steady"
      # design choice: pilates maps to resistance training, not mobility
      assert Mapping.map_sport_name("pilates") == "strength"
      assert Mapping.map_sport_name("kitesurfing") == "other"
      assert Mapping.map_sport_name(nil) == "other"
      assert Mapping.mapped?("running")
      refute Mapping.mapped?("kitesurfing")
      # hard run (strain >= 14) upgrades to intense; an easy one stays steady
      assert Mapping.refine_kind_by_strain("cardio_steady", 16.0) == "cardio_intense"
      assert Mapping.refine_kind_by_strain("cardio_steady", 8.0) == "cardio_steady"
      assert Mapping.refine_kind_by_strain("strength", 20.0) == "strength"
    end
  end

  describe "WakeDate" do
    test "prefers the joined sleep's end (the wake instant), even for the ongoing cycle" do
      cycle = %{"start" => "2026-06-12T21:00:00.000Z", "end" => nil}
      sleep = %{"end" => "2026-06-13T05:00:00.000Z"}
      assert WakeDate.from_payload(cycle, sleep, @tz) == "2026-06-13"
    end

    test "pre- and post-midnight onsets yield distinct consecutive wake days" do
      # asleep 01:30 local Jun 11 (post-midnight), woke 08:00 Jun 11
      a =
        WakeDate.from_payload(
          %{"start" => "2026-06-10T23:30:00Z"},
          %{"end" => "2026-06-11T06:00:00Z"},
          @tz
        )

      # asleep 22:00 local Jun 11 (pre-midnight), woke 05:00 Jun 12
      b =
        WakeDate.from_payload(
          %{"start" => "2026-06-11T20:00:00Z"},
          %{"end" => "2026-06-12T03:00:00Z"},
          @tz
        )

      assert {a, b} == {"2026-06-11", "2026-06-12"}
    end

    test "sleepless fallback: cycle end (the next onset) with the noon rule" do
      # evening next-onset 22:00 local -> the wake was earlier that same day
      assert WakeDate.from_payload(%{"end" => "2026-06-11T20:00:00Z"}, nil, @tz) == "2026-06-11"
      # post-midnight next-onset 01:30 local Jun 11 -> the wake was the previous day
      assert WakeDate.from_payload(%{"end" => "2026-06-10T23:30:00Z"}, nil, @tz) == "2026-06-10"
    end

    test "sleepless fallback: ongoing cycle's own onset with the noon rule" do
      # evening onset 23:00 local Jun 12 -> wakes the next morning
      assert WakeDate.from_payload(%{"start" => "2026-06-12T21:00:00Z"}, nil, @tz) ==
               "2026-06-13"

      # post-midnight onset 01:30 local Jun 11 -> wakes later the same day
      assert WakeDate.from_payload(%{"start" => "2026-06-10T23:30:00Z"}, nil, @tz) ==
               "2026-06-11"
    end

    test "undatable payloads return nil" do
      assert WakeDate.from_payload(%{}, nil, @tz) == nil
      assert WakeDate.from_payload(%{"start" => "garbage"}, %{"end" => 42}, @tz) == nil
    end
  end

  describe "sync" do
    test "upserts SCORED workouts + cycles (recovery+sleep joined), records sync_state" do
      connect()

      stub_api(%{
        workouts: %{
          "records" => [
            %{
              "id" => "w1",
              "sport_name" => "running",
              "start" => "2026-06-20T07:00:00Z",
              "end" => "2026-06-20T07:45:00Z",
              "score_state" => "SCORED",
              "score" => %{"strain" => 16.0, "kilojoule" => 2092.0}
            },
            %{
              "id" => "w2",
              "sport_name" => "yoga",
              "start" => "2026-06-20T18:00:00Z",
              "end" => "2026-06-20T18:30:00Z",
              "score_state" => "PENDING_SCORE"
            }
          ],
          "next_token" => nil
        },
        cycles: %{
          "records" => [
            %{
              "id" => 100,
              "start" => "2026-06-19T21:30:00Z",
              "score_state" => "SCORED",
              "score" => %{"strain" => 12.0, "kilojoule" => 8368.0}
            }
          ],
          "next_token" => nil
        },
        recoveries: %{
          "records" => [
            %{
              "cycle_id" => 100,
              "sleep_id" => "s1",
              "score_state" => "SCORED",
              "score" => %{
                "recovery_score" => 65,
                "hrv_rmssd_milli" => 45.0,
                "resting_heart_rate" => 52
              }
            }
          ],
          "next_token" => nil
        },
        sleeps: %{
          "records" => [
            %{
              "id" => "s1",
              "score_state" => "SCORED",
              "start" => "2026-06-19T21:30:00Z",
              "end" => "2026-06-20T05:00:00Z",
              "score" => %{
                "sleep_efficiency_percentage" => 91.0,
                "stage_summary" => %{"total_in_bed_time_milli" => 27_000_000}
              }
            }
          ],
          "next_token" => nil
        }
      })

      assert {:ok, counts} = Whoop.force_sync(lookback_days: 30, tz: @tz)
      assert counts.workouts_upserted == 1
      assert counts.workouts_skipped == 1
      assert counts.cycles_processed == 1
      assert counts.biometric_upserted == 1
      assert counts.errors == 0

      assert %{rows: [[connection_id]]} =
               Repo.query!(
                 "SELECT connection_id FROM health_source_instances WHERE connector = 'whoop'",
                 []
               )

      assert String.starts_with?(connection_id, "account:")
      refute String.contains?(connection_id, "10129")

      w =
        Repo.one(
          from(a in "activity_events",
            where: a.source == "whoop",
            select: %{kind: a.activity_kind, seid: a.source_event_id, kcal: a.active_kcal}
          )
        )

      assert w.seid == "whoop-workout-w1"
      assert w.kind == "cardio_intense"
      assert_in_delta w.kcal, 500.0, 0.5

      b =
        Repo.one(
          from(x in "biometric_daily",
            where: x.source == "whoop",
            select: %{
              rec: x.recovery_score,
              hrv: x.hrv_rmssd_ms,
              smin: x.sleep_minutes,
              eff: x.sleep_efficiency,
              tot: x.total_kcal_24h,
              seid: x.source_event_id,
              ld: x.local_date
            }
          )
        )

      assert b.seid == "whoop-cycle-100"
      # wake-day dated: asleep 23:30 local Jun 19, woke 07:00 local Jun 20
      assert b.ld == "2026-06-20"
      assert b.rec == 65
      assert b.hrv == 45.0
      assert b.smin == 450
      assert_in_delta b.eff, 0.91, 0.001
      assert_in_delta b.tot, 2000.0, 0.5

      assert [st] = Providers.sync_states("whoop")
      refute is_nil(st.last_success_at)
      assert st.last_row_count == 2
    end

    test "an API error is counted, not raised, and records a failure" do
      connect()
      Application.put_env(:mcp, :whoop_api_get, fn _url, _t -> {:ok, 500, "upstream boom"} end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors > 0

      assert [st] = Providers.sync_states("whoop")
      refute is_nil(st.last_error)
    end

    test "an invalid profile identity blocks provider data before normalization" do
      connect()
      Application.put_env(:mcp, :whoop_profile_get, fn -> {:ok, %{"email" => "private"}} end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, _token ->
        flunk("resource collections must not run without a stable account identity")
      end)

      assert {:ok, %{errors: 1, workouts_upserted: 0}} = Whoop.force_sync()
      assert Repo.aggregate("health_source_objects", :count) == 0
      assert Repo.aggregate("activity_events", :count) == 0
    end

    test "wake-day dating: consecutive nights, exact legacy adoption, and naps never drive dating" do
      connect()

      cycle_200 = %{
        "id" => 200,
        "start" => "2026-06-11T20:00:00Z",
        "end" => "2026-06-12T21:00:00Z",
        "score_state" => "SCORED",
        "score" => %{"strain" => 12.0}
      }

      recovery_200 = %{
        "cycle_id" => 200,
        "sleep_id" => "s200",
        "score_state" => "SCORED",
        "score" => %{"recovery_score" => 60}
      }

      sleep_200 = %{
        "id" => "s200",
        "score_state" => "SCORED",
        "start" => "2026-06-11T20:00:00Z",
        "end" => "2026-06-12T03:00:00Z",
        "score" => %{}
      }

      # The first normalized sync adopts an exact legacy row without rewriting
      # its compatibility timestamp, then treats the live overlap as a replay.
      Mcp.Health.upsert_biometric_daily(
        %{
          "source" => "whoop",
          "source_event_id" => "whoop-cycle-200",
          "local_date" => "2026-06-12",
          "recovery_score" => 60,
          "strain" => 12.0,
          "raw_payload" => %{
            "cycle" => cycle_200,
            "recovery" => recovery_200,
            "sleep" => sleep_200
          }
        },
        suppress_events: true,
        provider_compatibility: true
      )

      updated_at_before =
        Repo.one(
          from(x in "biometric_daily",
            where: x.source_event_id == "whoop-cycle-200",
            select: x.updated_at
          )
        )

      stub_api(%{
        workouts: %{"records" => [], "next_token" => nil},
        cycles: %{
          "records" => [
            # asleep 22:00 local Jun 11, woke 05:00 Jun 12
            cycle_200,
            # ongoing cycle: asleep 23:00 local Jun 12, woke 07:00 Jun 13
            %{
              "id" => 201,
              "start" => "2026-06-12T21:00:00Z",
              "end" => nil,
              "score_state" => "SCORED",
              "score" => %{"strain" => 5.0}
            }
          ],
          "next_token" => nil
        },
        recoveries: %{
          "records" => [
            recovery_200,
            %{
              "cycle_id" => 201,
              "sleep_id" => "s201",
              "score_state" => "SCORED",
              "score" => %{"recovery_score" => 80}
            }
          ],
          "next_token" => nil
        },
        sleeps: %{
          "records" => [
            sleep_200,
            %{
              "id" => "s201",
              "score_state" => "SCORED",
              "start" => "2026-06-12T21:00:00Z",
              "end" => "2026-06-13T05:00:00Z",
              "score" => %{}
            },
            # a nap with a misleading end date: only the recovery-joined sleep
            # may drive dating
            %{
              "id" => "nap1",
              "nap" => true,
              "score_state" => "SCORED",
              "start" => "2026-06-14T12:00:00Z",
              "end" => "2026-06-14T13:00:00Z",
              "score" => %{}
            }
          ],
          "next_token" => nil
        }
      })

      assert {:ok, counts} = Whoop.force_sync(lookback_days: 30, tz: @tz)
      assert counts.biometric_upserted == 2
      assert counts.errors == 0

      rows =
        Repo.all(
          from(x in "biometric_daily",
            where: x.source == "whoop",
            order_by: x.local_date,
            select: %{ld: x.local_date, seid: x.source_event_id}
          )
        )

      assert rows == [
               %{ld: "2026-06-12", seid: "whoop-cycle-200"},
               %{ld: "2026-06-13", seid: "whoop-cycle-201"}
             ]

      assert Repo.one(
               from(x in "biometric_daily",
                 where: x.source_event_id == "whoop-cycle-200",
                 select: x.updated_at
               )
             ) == updated_at_before
    end

    test "sliding-window omission preserves current recovery, sleep, wake date, and legacy values" do
      connect()

      cycle = %{
        "id" => 400,
        "start" => "2026-07-10T21:00:00Z",
        "end" => "2026-07-11T21:00:00Z",
        "score_state" => "SCORED",
        "score" => %{"strain" => 8.0}
      }

      recovery = %{
        "cycle_id" => 400,
        "sleep_id" => "s400",
        "score_state" => "SCORED",
        "score" => %{
          "recovery_score" => 70,
          "hrv_rmssd_milli" => 40.0,
          "resting_heart_rate" => 55
        }
      }

      sleep = %{
        "id" => "s400",
        "start" => "2026-07-10T21:00:00Z",
        "end" => "2026-07-11T05:00:00Z",
        "score_state" => "SCORED",
        "score" => %{
          "sleep_efficiency_percentage" => 90.0,
          "stage_summary" => %{"total_in_bed_time_milli" => 28_800_000}
        }
      }

      stub_api(%{
        workouts: %{"records" => [], "next_token" => nil},
        cycles: %{"records" => [cycle], "next_token" => nil},
        recoveries: %{"records" => [recovery], "next_token" => nil},
        sleeps: %{"records" => [sleep], "next_token" => nil}
      })

      assert {:ok, %{biometric_upserted: 1, errors: 0}} =
               Whoop.force_sync(lookback_days: 30, tz: @tz)

      assert [[cycle_object_id, 1, cycle_source_hash, "2026-07-11"]] =
               Repo.query!(
                 """
                 SELECT id, revision, source_hash, local_date
                 FROM health_source_objects
                 WHERE resource_kind = 'whoop.cycle' AND external_id = '400'
                 """,
                 []
               ).rows

      stub_api(%{
        workouts: %{"records" => [], "next_token" => nil},
        cycles: %{"records" => [cycle], "next_token" => nil},
        recoveries: %{"records" => [], "next_token" => nil},
        sleeps: %{"records" => [], "next_token" => nil}
      })

      assert {:ok, %{cycles_processed: 1, biometric_upserted: 1, errors: 0}} =
               Whoop.force_sync(lookback_days: 30, tz: @tz)

      assert [[^cycle_object_id, 1, ^cycle_source_hash, "2026-07-11"]] =
               Repo.query!(
                 """
                 SELECT id, revision, source_hash, local_date
                 FROM health_source_objects
                 WHERE resource_kind = 'whoop.cycle' AND external_id = '400'
                 """,
                 []
               ).rows

      assert [[1]] =
               Repo.query!(
                 """
                 SELECT COUNT(*)
                 FROM health_source_objects
                 WHERE resource_kind = 'whoop.cycle' AND external_id = '400'
                 """,
                 []
               ).rows

      assert [[70, 40.0, 55.0, 480, 8.0, "2026-07-11", raw_payload]] =
               Repo.query!(
                 """
                 SELECT recovery_score, hrv_rmssd_ms, rhr_bpm, sleep_minutes,
                        strain, local_date, raw_payload
                 FROM biometric_daily
                 WHERE source_event_id = 'whoop-cycle-400'
                 """,
                 []
               ).rows

      assert %{"cycle" => ^cycle, "recovery" => ^recovery, "sleep" => ^sleep} =
               Jason.decode!(raw_payload)

      assert [
               ["whoop.cycle", "upsert", "projected", 1],
               ["whoop.recovery", "upsert", "projected", 1],
               ["whoop.sleep", "upsert", "projected", 1]
             ] =
               Repo.query!(
                 """
                 SELECT resource_kind, operation, projection_state, is_current
                 FROM health_source_objects
                 WHERE is_current = 1
                 ORDER BY resource_kind
                 """,
                 []
               ).rows
    end

    test "a failed sleeps fetch skips cycles for the run instead of re-dating them" do
      connect()

      Application.put_env(:mcp, :whoop_api_get, fn url, _token ->
        if String.contains?(url, "/activity/sleep") do
          {:ok, 500, "sleep endpoint down"}
        else
          page =
            cond do
              String.contains?(url, "/activity/workout") ->
                %{
                  "records" => [
                    %{
                      "id" => "w9",
                      "sport_name" => "running",
                      "start" => "2026-06-12T07:00:00Z",
                      "end" => "2026-06-12T07:30:00Z",
                      "score_state" => "SCORED",
                      "score" => %{"strain" => 8.0, "kilojoule" => 1000.0}
                    }
                  ]
                }

              String.contains?(url, "/cycle") ->
                %{
                  "records" => [
                    %{
                      "id" => 300,
                      "start" => "2026-06-11T20:00:00Z",
                      "score_state" => "SCORED",
                      "score" => %{"strain" => 10.0}
                    }
                  ]
                }

              true ->
                %{"records" => []}
            end

          {:ok, 200, Jason.encode!(page)}
        end
      end)

      assert {:ok, counts} = Whoop.force_sync(lookback_days: 30, tz: @tz)
      assert counts.errors == 1
      assert counts.cycles_skipped == 1
      assert counts.biometric_upserted == 0
      # workouts don't depend on the recovery/sleep join and still land
      assert counts.workouts_upserted == 1

      assert Repo.aggregate(from(x in "biometric_daily", where: x.source == "whoop"), :count) ==
               0

      assert [["whoop.workout"]] =
               Repo.query!(
                 "SELECT resource_kind FROM health_source_objects WHERE is_current = 1 ORDER BY resource_kind",
                 []
               ).rows
    end
  end

  describe "facade" do
    test "force_sync fails clearly when not connected" do
      assert {:error, msg} = Whoop.force_sync()
      assert msg =~ "not connected"
    end

    test "status reports configured + connected" do
      connect()
      st = Whoop.status()
      assert st.configured
      assert st.connected
    end

    test "unmapped_sports surfaces sport_names missing from the dictionary" do
      Mcp.Health.upsert_activity(
        %{
          "source" => "whoop",
          "source_event_id" => "whoop-workout-x",
          "started_at" => "2026-06-20T07:00:00Z",
          "ended_at" => "2026-06-20T07:30:00Z",
          "activity_kind" => "other",
          "raw_payload" => %{"sport_name" => "kitesurfing"}
        },
        provider_compatibility: true
      )

      assert [%{"sport_name" => "kitesurfing", "count" => 1}] = Whoop.unmapped_sports()
    end
  end
end
