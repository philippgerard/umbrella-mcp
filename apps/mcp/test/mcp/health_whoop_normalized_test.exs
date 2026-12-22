defmodule Mcp.Health.WhoopNormalizedTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.{Ingest, Resolver}
  alias Mcp.Health.Whoop.{Backfill, Normalizer, SourceIdentity}
  alias Mcp.Repos.Health, as: Repo

  @tz "Europe/Berlin"
  @connection_id "account:test-whoop"
  @repo_query_event [:mcp, :repo, :query]

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "WHOOP evidence is normalized first while established reads retain parity" do
    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_workout(workout(), @tz, connection_id: @connection_id)

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), sleep(), @tz,
               connection_id: @connection_id
             )

    assert [
             ["whoop.cycle", "whoop", ""],
             ["whoop.recovery", "whoop", ""],
             ["whoop.sleep", "whoop", ""],
             ["whoop.workout", "whoop", ""]
           ] =
             query!(
               "SELECT resource_kind, producer, device_id FROM health_source_objects ORDER BY resource_kind"
             )

    assert [["whoop", @connection_id]] =
             query!("SELECT connector, connection_id FROM health_source_instances")

    assert [["cloud_pull"], ["cloud_pull"]] =
             query!("SELECT transport_kind FROM health_ingest_batches ORDER BY id")

    assert [["hrv.rmssd", "rmssd", 45.0]] =
             query!(
               "SELECT metric_id, method, value FROM health_observations WHERE metric_id LIKE 'hrv.%'"
             )

    assert [] = query!("SELECT metric_id FROM health_observations WHERE metric_id = 'hrv.sdnn'")

    assert [["whoop-workout-w1", "cardio_intense", 500.0]] =
             query!(
               "SELECT source_event_id, activity_kind, active_kcal FROM activity_events WHERE source = 'whoop'"
             )

    assert [["whoop-cycle-100", "2026-06-20", 65, 45.0, 450, 0.91, 12.0, 2000.0]] =
             query!("""
             SELECT source_event_id, local_date, recovery_score, hrv_rmssd_ms,
                    sleep_minutes, sleep_efficiency, strain, total_kcal_24h
             FROM biometric_daily WHERE source = 'whoop'
             """)

    summary = Mcp.Health.daily_summary("2026-06-20")
    assert summary["activity"]["event_count"] == 1
    assert summary["activity"]["active_kcal_total"] == 500
    assert summary["biometric"]["recovery_score"] == 65
    assert summary["biometric"]["hrv_rmssd_ms"] == 45.0

    assert {:ok, day} = Resolver.day("2026-06-20")

    assert %{"selected" => %{"value" => 45.0, "method" => "rmssd"}} =
             day["metrics"]["hrv.rmssd"]

    assert %{"selected" => %{"value" => 65.0}} =
             day["assessments"]["whoop.recovery_score"]
  end

  test "pending and unscorable provider states remain evidence but never become legacy values" do
    pending_workout =
      workout()
      |> Map.put("id", "pending-workout")
      |> Map.put("score_state", "PENDING_SCORE")
      |> Map.put("score", %{"strain" => 20.0, "kilojoule" => 9999.0})

    unscorable_cycle =
      cycle()
      |> Map.put("id", 101)
      |> Map.put("score_state", "UNSCORABLE")
      |> Map.put("score", %{"strain" => 20.0, "kilojoule" => 9999.0})

    assert {:ok, _} =
             Normalizer.ingest_workout(pending_workout, @tz, connection_id: @connection_id)

    assert {:ok, _} =
             Normalizer.ingest_cycle_group(unscorable_cycle, nil, nil, @tz,
               connection_id: @connection_id
             )

    assert [["pending"], ["unscorable"]] =
             query!("SELECT state FROM health_provider_assessments ORDER BY state")

    assert [[0]] = query!("SELECT COUNT(*) FROM health_observations")
    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")
    assert [[0]] = query!("SELECT COUNT(*) FROM biometric_daily WHERE source = 'whoop'")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")
  end

  test "scored revisions becoming pending or unscorable remove owned compatibility values" do
    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_workout(workout(), @tz, connection_id: @connection_id)

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), sleep(), @tz,
               connection_id: @connection_id
             )

    pending_workout =
      workout()
      |> Map.put("updated_at", "2026-06-21T08:00:00Z")
      |> Map.put("score_state", "PENDING_SCORE")
      |> Map.put("score", %{})

    unscorable_cycle =
      cycle()
      |> Map.put("updated_at", "2026-06-21T08:00:00Z")
      |> Map.put("score_state", "UNSCORABLE")
      |> Map.put("score", %{})

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_workout(pending_workout, @tz, connection_id: @connection_id)

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_cycle_group(unscorable_cycle, nil, nil, @tz,
               connection_id: @connection_id
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")
    assert [[0]] = query!("SELECT COUNT(*) FROM biometric_daily WHERE source = 'whoop'")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    assert [["pending"], ["unscorable"]] =
             query!("""
             SELECT pa.state
             FROM health_provider_assessments pa
             JOIN health_source_objects so ON so.id = pa.source_object_id
             WHERE so.is_current = 1
               AND so.resource_kind IN ('whoop.workout', 'whoop.cycle')
             ORDER BY pa.state
             """)

    assert :ok = Mcp.Health.Whoop.CompatibilityProjection.audit_owned_targets()

    assert {:ok, %{"operation" => "duplicate"}} =
             Normalizer.ingest_workout(pending_workout, @tz, connection_id: @connection_id)

    assert {:ok, %{"operation" => "duplicate"}} =
             Normalizer.ingest_cycle_group(unscorable_cycle, nil, nil, @tz,
               connection_id: @connection_id
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")
    assert [[0]] = query!("SELECT COUNT(*) FROM biometric_daily WHERE source = 'whoop'")
  end

  test "an unscored transition rolls back when its owned compatibility row drifted" do
    assert {:ok, _} =
             Normalizer.ingest_workout(workout(), @tz, connection_id: @connection_id)

    Repo.query!(
      "UPDATE activity_events SET active_kcal = 999 WHERE source_event_id = 'whoop-workout-w1'",
      []
    )

    pending_workout =
      workout()
      |> Map.put("updated_at", "2026-06-21T08:00:00Z")
      |> Map.put("score_state", "PENDING_SCORE")
      |> Map.put("score", %{})

    assert {:error,
            %{
              "code" => "legacy_projection_drift",
              "receipt" => %{"status" => "failed", "failure_phase" => "projection"}
            }} =
             Normalizer.ingest_workout(pending_workout, @tz, connection_id: @connection_id)

    assert [[1, "projected", 1], [2, "accepted", 0]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'whoop.workout'
             ORDER BY revision
             """)

    assert [[999.0]] =
             query!(
               "SELECT active_kcal FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
  end

  test "provider account identity is pseudonymous and account switches fail closed on legacy collisions" do
    assert {:ok, first_connection} = SourceIdentity.from_profile(%{"user_id" => 10_129})
    assert {:ok, same_connection} = SourceIdentity.from_profile(%{"user_id" => "10129"})
    assert {:ok, other_connection} = SourceIdentity.from_profile(%{"user_id" => 20_999})

    assert first_connection == same_connection
    assert first_connection != other_connection
    assert String.starts_with?(first_connection, "account:")
    refute String.contains?(first_connection, "10129")
    assert {:error, "invalid_source_identity"} = SourceIdentity.from_profile(%{})

    assert {:error, "source_identity_mismatch"} =
             workout()
             |> Map.put("user_id", 20_999)
             |> Normalizer.ingest_workout(@tz, connection_id: first_connection)

    assert {:ok, _} =
             Normalizer.ingest_workout(workout(), @tz, connection_id: first_connection)

    assert {:error, %{"code" => "legacy_projection_collision"}} =
             Normalizer.ingest_workout(workout(), @tz, connection_id: other_connection)

    assert [[^first_connection, "projected", 1], [^other_connection, "accepted", 0]] =
             query!("""
             SELECT si.connection_id, so.projection_state, so.is_current
             FROM health_source_objects so
             JOIN health_source_instances si ON si.id = so.source_instance_id
             ORDER BY so.id
             """)

    assert [[1]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")
  end

  test "provider corrections allocate core revisions and exact replays do not rewrite compatibility rows" do
    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), sleep(), @tz,
               connection_id: @connection_id
             )

    corrected_recovery =
      recovery()
      |> Map.put("updated_at", "2026-06-21T08:00:00Z")
      |> put_in(["score", "recovery_score"], 75)

    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), corrected_recovery, sleep(), @tz,
               connection_id: @connection_id
             )

    Repo.query!(
      "UPDATE biometric_daily SET updated_at = 123456 WHERE source_event_id = 'whoop-cycle-100'",
      []
    )

    assert {:ok, %{"operation" => "duplicate"}} =
             Normalizer.ingest_cycle_group(cycle(), corrected_recovery, sleep(), @tz,
               connection_id: @connection_id
             )

    assert [[1, "superseded", 0], [2, "projected", 1]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'whoop.recovery'
             ORDER BY revision
             """)

    assert [[75, 123_456]] =
             query!(
               "SELECT recovery_score, updated_at FROM biometric_daily WHERE source_event_id = 'whoop-cycle-100'"
             )

    assert [[4]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
  end

  test "an explicit WHOOP tombstone removes owned compatibility data and replays idempotently" do
    assert {:ok, _} =
             Normalizer.ingest_workout(workout(), @tz, connection_id: @connection_id)

    tombstone = %{
      "source" => %{
        "connector" => "whoop",
        "connection_id" => @connection_id,
        "transport_kind" => "cloud_webhook"
      },
      "idempotency_key" => "whoop-workout-w1-delete",
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "whoop.workout",
          "external_id" => "w1",
          "operation" => "delete",
          "provider_revision" => "deleted-1",
          "mapping_version" => Normalizer.mapping_version()
        }
      ]
    }

    assert {:ok, %{"status" => "projected"} = projected} =
             Ingest.ingest_provider_batch(tombstone)

    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")

    assert [[2, "tombstoned", 1]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'whoop.workout' AND is_current = 1
             """)

    assert {:ok, %{"sessions" => []}} = Resolver.sessions("2026-06-20", "2026-06-20")

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             Ingest.ingest_provider_batch(tombstone)

    assert same_id == projected["id"]
    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
  end

  test "explicit sleep and recovery tombstones reproject their dependent cycle without deleting it" do
    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), sleep(), @tz,
               connection_id: @connection_id
             )

    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_provider_batch(tombstone("whoop.sleep", "s1", "sleep-delete-1"))

    assert [[65, 45.0, 52.0, nil, nil, 12.0, sleep_deleted_raw]] =
             query!("""
             SELECT recovery_score, hrv_rmssd_ms, rhr_bpm, sleep_minutes,
                    sleep_efficiency, strain, raw_payload
             FROM biometric_daily
             WHERE source_event_id = 'whoop-cycle-100'
             """)

    assert %{"cycle" => cycle, "recovery" => recovery, "sleep" => nil} =
             Jason.decode!(sleep_deleted_raw)

    assert cycle == cycle()
    assert recovery == recovery()

    assert [
             ["whoop.cycle", "upsert", "projected"],
             ["whoop.recovery", "upsert", "projected"],
             ["whoop.sleep", "delete", "tombstoned"]
           ] =
             query!("""
             SELECT resource_kind, operation, projection_state
             FROM health_source_objects
             WHERE is_current = 1
             ORDER BY resource_kind
             """)

    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_provider_batch(tombstone("whoop.recovery", "100", "recovery-delete-1"))

    assert [[nil, nil, nil, nil, nil, 12.0, recovery_deleted_raw]] =
             query!("""
             SELECT recovery_score, hrv_rmssd_ms, rhr_bpm, sleep_minutes,
                    sleep_efficiency, strain, raw_payload
             FROM biometric_daily
             WHERE source_event_id = 'whoop-cycle-100'
             """)

    assert %{"cycle" => cycle, "recovery" => nil, "sleep" => nil} =
             Jason.decode!(recovery_deleted_raw)

    assert cycle == cycle()

    assert [
             ["whoop.cycle", "upsert", "projected"],
             ["whoop.recovery", "delete", "tombstoned"],
             ["whoop.sleep", "delete", "tombstoned"]
           ] =
             query!("""
             SELECT resource_kind, operation, projection_state
             FROM health_source_objects
             WHERE is_current = 1
             ORDER BY resource_kind
             """)
  end

  test "a calibrating recovery keeps its numeric evidence and legacy value" do
    calibrating_recovery = calibrating_recovery()

    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), calibrating_recovery, sleep(), @tz,
               connection_id: @connection_id
             )

    assert [["calibrating", 65.0, "complete"]] =
             query!("""
             SELECT state, value, completeness
             FROM health_provider_assessments
             WHERE assessment_id = 'whoop.recovery_score'
             """)

    assert [[65, 45.0, 52.0]] =
             query!("""
             SELECT recovery_score, hrv_rmssd_ms, rhr_bpm
             FROM biometric_daily
             WHERE source_event_id = 'whoop-cycle-100'
             """)
  end

  test "legacy backfill adopts a calibrating recovery with its numeric score" do
    calibrating_recovery = calibrating_recovery()
    seed_exact_legacy_biometric(calibrating_recovery)

    assert {:ok, %{operation: :backfilled, processed_count: 1}} = run_backfill()

    assert [["calibrating", 65.0, "complete"]] =
             query!("""
             SELECT state, value, completeness
             FROM health_provider_assessments
             WHERE assessment_id = 'whoop.recovery_score'
             """)

    assert [[65, 45.0, 52.0]] =
             query!("""
             SELECT recovery_score, hrv_rmssd_ms, rhr_bpm
             FROM biometric_daily
             WHERE source_event_id = 'whoop-cycle-100'
             """)
  end

  test "a sleep with a foreign id cannot enter another cycle's compatibility projection" do
    foreign_sleep =
      sleep()
      |> Map.put("id", "s2")
      |> Map.put("start", "2026-06-21T21:30:00Z")
      |> Map.put("end", "2026-06-22T05:00:00Z")

    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), foreign_sleep, @tz,
               connection_id: @connection_id
             )

    assert [[65, 45.0, 52.0, nil, nil, "2026-06-20", raw_payload]] =
             query!("""
             SELECT recovery_score, hrv_rmssd_ms, rhr_bpm, sleep_minutes,
                    sleep_efficiency, local_date, raw_payload
             FROM biometric_daily
             WHERE source_event_id = 'whoop-cycle-100'
             """)

    assert %{"cycle" => cycle, "recovery" => recovery, "sleep" => nil} =
             Jason.decode!(raw_payload)

    assert cycle == cycle()
    assert recovery == recovery()

    assert [["whoop.sleep", "s2", "2026-06-22"]] =
             query!("""
             SELECT resource_kind, external_id, local_date
             FROM health_source_objects
             WHERE resource_kind = 'whoop.sleep' AND is_current = 1
             """)
  end

  test "a recovery from another cycle fails closed while numeric and string cycle ids match" do
    mismatched_recovery = Map.put(recovery(), "cycle_id", 999)

    assert {:error, "recovery_cycle_mismatch"} =
             Normalizer.ingest_cycle_group(cycle(), mismatched_recovery, sleep(), @tz,
               connection_id: @connection_id
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM biometric_daily WHERE source = 'whoop'")

    string_cycle_recovery = Map.put(recovery(), "cycle_id", "100")

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_cycle_group(cycle(), string_cycle_recovery, sleep(), @tz,
               connection_id: @connection_id
             )

    assert [["100", "100"]] =
             query!("""
             SELECT external_id, CAST(json_extract(envelope_json, '$.payload.cycle_id') AS TEXT)
             FROM health_source_objects
             WHERE resource_kind = 'whoop.recovery' AND is_current = 1
             """)
  end

  test "c-only omission loads recovery by its indexed cycle key without JSON history scans" do
    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), sleep(), @tz,
               connection_id: @connection_id
             )

    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler_id,
               @repo_query_event,
               &__MODULE__.forward_repo_query/4,
               {self(), Repo}
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, %{"operation" => "projected"}} =
             Normalizer.ingest_cycle_group(cycle(), nil, nil, @tz, connection_id: @connection_id)

    queries = take_repo_queries()

    refute Enum.any?(queries, fn {query, _params} ->
             normalized = String.downcase(query)

             String.contains?(normalized, "health_source_objects") and
               String.contains?(normalized, "json_extract") and
               String.contains?(normalized, "cycle_id")
           end)

    recovery_lookups =
      Enum.filter(queries, fn {query, params} ->
        normalized = String.downcase(query)

        String.contains?(normalized, "health_source_objects") and
          String.contains?(normalized, "external_id = ?") and
          String.contains?(normalized, "is_current = 1") and
          (String.contains?(normalized, "'whoop.recovery'") or "whoop.recovery" in params)
      end)

    assert length(recovery_lookups) == 2

    Enum.each(recovery_lookups, fn {query, params} ->
      plans =
        Repo.query!("EXPLAIN QUERY PLAN " <> query, params).rows
        |> Enum.map(&List.last/1)

      assert Enum.any?(plans, fn plan ->
               String.contains?(plan, "idx_health_source_objects_current") and
                 String.contains?(plan, "external_id=?")
             end)
    end)
  end

  test "legacy drift rolls back normalized activation and every compatibility write" do
    assert {:ok, _} =
             Normalizer.ingest_cycle_group(cycle(), recovery(), sleep(), @tz,
               connection_id: @connection_id
             )

    Repo.query!(
      """
      UPDATE biometric_daily
      SET recovery_score = 999, updated_at = 424242
      WHERE source_event_id = 'whoop-cycle-100'
      """,
      []
    )

    corrected_recovery =
      recovery()
      |> Map.put("updated_at", "2026-06-21T08:00:00Z")
      |> put_in(["score", "recovery_score"], 75)

    assert {:error,
            %{
              "code" => "legacy_projection_drift",
              "receipt" => %{"status" => "failed", "failure_phase" => "projection"}
            }} =
             Normalizer.ingest_cycle_group(cycle(), corrected_recovery, sleep(), @tz,
               connection_id: @connection_id
             )

    assert [[1, "projected", 1], [2, "accepted", 0]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'whoop.recovery'
             ORDER BY revision
             """)

    assert [[999, 424_242]] =
             query!(
               "SELECT recovery_score, updated_at FROM biometric_daily WHERE source_event_id = 'whoop-cycle-100'"
             )

    assert {:ok, day} = Resolver.day("2026-06-20")

    assert %{"selected" => %{"value" => 65.0}} =
             day["assessments"]["whoop.recovery_score"]
  end

  test "legacy backfill adopts exact rows idempotently without touching updated_at" do
    seed_exact_legacy_rows()

    Repo.query!(
      "UPDATE activity_events SET updated_at = 111111 WHERE source_event_id = 'whoop-workout-w1'",
      []
    )

    Repo.query!(
      "UPDATE biometric_daily SET updated_at = 222222 WHERE source_event_id = 'whoop-cycle-100'",
      []
    )

    assert {:ok, %{operation: :backfilled, processed_count: 2}} = run_backfill()

    assert [[111_111]] =
             query!(
               "SELECT updated_at FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )

    assert [[222_222]] =
             query!(
               "SELECT updated_at FROM biometric_daily WHERE source_event_id = 'whoop-cycle-100'"
             )

    assert [[2]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
    assert [[4]] = query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")

    assert [["100"]] =
             query!("""
             SELECT external_id
             FROM health_source_objects
             WHERE resource_kind = 'whoop.recovery' AND is_current = 1
             """)

    assert [["complete", 2, 0, nil]] =
             query!(
               "SELECT status, processed_count, error_count, last_error_code FROM health_provider_backfills"
             )

    assert {:ok, %{operation: :noop, processed_count: 2}} = run_backfill()
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[4]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "legacy backfill adopts the code-owned Pilates mapping transition without rewriting history" do
    legacy_workout = workout() |> Map.put("sport_name", "pilates")

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w1",
        "started_at" => legacy_workout["start"],
        "ended_at" => legacy_workout["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "mobility",
        "active_kcal" => 500.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => legacy_workout
      },
      provider_compatibility: true
    )

    Repo.query!(
      "UPDATE activity_events SET updated_at = 444444 WHERE source_event_id = 'whoop-workout-w1'",
      []
    )

    assert {:ok, %{operation: :backfilled, processed_count: 1}} = run_backfill()

    assert [["mobility", 444_444]] =
             query!(
               "SELECT activity_kind, updated_at FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    assert [["strength"]] =
             query!("""
             SELECT canonical_type
             FROM health_sessions
             WHERE source_object_id = (
               SELECT id FROM health_source_objects
               WHERE resource_kind = 'whoop.workout' AND external_id = 'w1' AND is_current = 1
             )
             """)

    assert {:ok, %{operation: :noop, processed_count: 1}} = run_backfill()

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_workout(legacy_workout, @tz, connection_id: @connection_id)

    assert [["mobility", 444_444]] =
             query!(
               "SELECT activity_kind, updated_at FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )

    revised_workout = Map.put(legacy_workout, "updated_at", "2026-06-21T08:00:00Z")

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_workout(revised_workout, @tz, connection_id: @connection_id)

    assert [["strength"]] =
             query!(
               "SELECT activity_kind FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )
  end

  test "legacy Pilates adoption survives a partial backfill retry" do
    pilates = workout() |> Map.put("sport_name", "pilates")
    drifting = workout() |> Map.put("id", "w2")

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w1",
        "started_at" => pilates["start"],
        "ended_at" => pilates["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "mobility",
        "active_kcal" => 500.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => pilates
      },
      provider_compatibility: true
    )

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w2",
        "started_at" => drifting["start"],
        "ended_at" => drifting["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 999.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => drifting
      },
      provider_compatibility: true
    )

    assert {:error, %{code: "legacy_projection_drift", processed_count: 1, error_count: 1}} =
             run_backfill()

    assert [["whoop-workout-w1"]] =
             query!("SELECT target_event_id FROM health_legacy_projection_ownership")

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w2",
        "started_at" => drifting["start"],
        "ended_at" => drifting["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 500.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => drifting
      },
      provider_compatibility: true
    )

    assert {:ok, %{operation: :backfilled, processed_count: 2}} = run_backfill()

    assert [["mobility"], ["cardio_intense"]] =
             query!(
               "SELECT activity_kind FROM activity_events WHERE source = 'whoop' ORDER BY id"
             )

    assert [["strength"]] =
             query!("""
             SELECT canonical_type
             FROM health_sessions session
             JOIN health_source_objects object ON object.id = session.source_object_id
             WHERE object.resource_kind = 'whoop.workout' AND object.external_id = 'w1'
               AND object.is_current = 1
             """)
  end

  test "completed WHOOP backfills audit owned legacy rows before returning noop" do
    seed_exact_legacy_rows()
    assert {:ok, %{operation: :backfilled, processed_count: 2}} = run_backfill()

    Repo.query!(
      "UPDATE activity_events SET active_kcal = 999 WHERE source_event_id = 'whoop-workout-w1'",
      []
    )

    assert {:error, %{code: "legacy_projection_drift", processed_count: 2, error_count: 1}} =
             run_backfill()

    assert [["failed", "legacy_projection_drift"]] =
             query!("SELECT status, last_error_code FROM health_provider_backfills")

    assert [[999.0]] =
             query!(
               "SELECT active_kcal FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )
  end

  test "completed WHOOP backfills adopt newly added exact legacy rows instead of returning noop" do
    seed_exact_legacy_rows()
    assert {:ok, %{operation: :backfilled, processed_count: 2}} = run_backfill()

    second = workout() |> Map.put("id", "w2")

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w2",
        "started_at" => second["start"],
        "ended_at" => second["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 500.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => second
      },
      provider_compatibility: true
    )

    assert {:ok, %{operation: :backfilled, processed_count: 3}} = run_backfill()
    assert [[3]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
    assert {:ok, %{operation: :noop, processed_count: 3}} = run_backfill()
  end

  test "historical activity-kind transitions outside the exact Pilates case fail closed" do
    rows = [
      {workout() |> Map.put("sport_name", "pilates"), "other"},
      {workout() |> Map.put("id", "w2") |> Map.put("sport_name", "weightlifting"), "mobility"}
    ]

    Enum.each(rows, fn {raw, activity_kind} ->
      Mcp.Health.upsert_activity(
        %{
          "source" => "whoop",
          "source_event_id" => "whoop-workout-#{raw["id"]}",
          "started_at" => raw["start"],
          "ended_at" => raw["end"],
          "local_date" => "2026-06-20",
          "activity_kind" => activity_kind,
          "active_kcal" => 500.0,
          "intensity" => 16.0 / 21,
          "raw_payload" => raw
        },
        provider_compatibility: true
      )
    end)

    assert {:error, %{code: "legacy_projection_drift", processed_count: 0, error_count: 2}} =
             run_backfill()

    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
  end

  test "legacy backfill fails closed on semantic mismatch" do
    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w1",
        "started_at" => workout()["start"],
        "ended_at" => workout()["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 999.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => workout()
      },
      provider_compatibility: true
    )

    Repo.query!(
      "UPDATE activity_events SET updated_at = 333333 WHERE source_event_id = 'whoop-workout-w1'",
      []
    )

    assert {:error, %{code: "legacy_projection_drift", processed_count: 0, error_count: 1}} =
             run_backfill()

    assert [[999.0, 333_333]] =
             query!(
               "SELECT active_kcal, updated_at FROM activity_events WHERE source_event_id = 'whoop-workout-w1'"
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")

    assert [["failed", "legacy_projection_drift"]] =
             query!("SELECT status, last_error_code FROM health_provider_backfills")
  end

  test "legacy backfill cannot complete when a syntactically valid row is not adopted" do
    pending_raw = Map.put(workout(), "score_state", "PENDING_SCORE")

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w1",
        "started_at" => pending_raw["start"],
        "ended_at" => pending_raw["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 500.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => pending_raw
      },
      provider_compatibility: true
    )

    assert {:error, %{code: "legacy_projection_incomplete", processed_count: 1, error_count: 1}} =
             run_backfill()

    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    assert [["failed", "legacy_projection_incomplete"]] =
             query!("SELECT status, last_error_code FROM health_provider_backfills")
  end

  defp run_backfill do
    Backfill.run(
      tz: @tz,
      connection_id: @connection_id,
      lock_trans: fn _lock, fun -> fun.() end
    )
  end

  defp seed_exact_legacy_rows do
    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-w1",
        "started_at" => workout()["start"],
        "ended_at" => workout()["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 500.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => workout()
      },
      provider_compatibility: true
    )

    seed_exact_legacy_biometric(recovery())
  end

  defp seed_exact_legacy_biometric(recovery) do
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
          "cycle" => cycle(),
          "recovery" => recovery,
          "sleep" => sleep()
        }
      },
      suppress_events: true,
      provider_compatibility: true
    )
  end

  defp tombstone(resource_kind, external_id, idempotency_key) do
    %{
      "source" => %{
        "connector" => "whoop",
        "connection_id" => @connection_id,
        "transport_kind" => "cloud_webhook"
      },
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => resource_kind,
          "external_id" => external_id,
          "operation" => "delete",
          "provider_revision" => idempotency_key,
          "mapping_version" => Normalizer.mapping_version()
        }
      ]
    }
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
        "distance_meter" => 8_000.0,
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

  defp calibrating_recovery do
    put_in(recovery(), ["score", "user_calibrating"], true)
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

  defp query!(sql) do
    %{rows: rows} = Repo.query!(sql, [])
    rows
  end

  @doc false
  def forward_repo_query(_event, _measurements, %{repo: repo} = metadata, {pid, repo}) do
    send(pid, {:health_repo_query, metadata.query, Map.get(metadata, :params, [])})
  end

  def forward_repo_query(_event, _measurements, _metadata, _config), do: :ok

  defp take_repo_queries(queries \\ []) do
    receive do
      {:health_repo_query, query, params} -> take_repo_queries([{query, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end
end
