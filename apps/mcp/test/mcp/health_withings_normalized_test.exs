defmodule Mcp.Health.WithingsNormalizedTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Health.Resolver
  alias Mcp.Health.Withings.{Backfill, Normalizer}
  alias Mcp.Repos.Health, as: Repo

  @tz "Europe/Berlin"
  @connection_id "account:withings-normalized-test"

  setup do
    owners =
      for repo <- [Mcp.Repos.Health, Mcp.Repos.Triggers, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_emits = Application.get_env(:mcp, :trigger_emits)
    Application.put_env(:mcp, :trigger_emits, :enabled)

    on_exit(fn ->
      restore_env(:trigger_emits, previous_emits)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "the controlled mapping preserves units, zeroes, unknowns, and temperature priority" do
    measures = [
      measure(1, 72_500, -3),
      measure(4, 181, -2),
      measure(5, 54_500, -3),
      measure(6, 180, -1),
      measure(8, 13_000, -3),
      measure(9, 80, 0),
      measure(10, 120, 0),
      measure(11, 0, 0),
      measure(12, 365, -1),
      measure(54, 975, -1),
      measure(71, 367, -1),
      measure(73, 332, -1),
      measure(76, 30_000, -3),
      measure(77, 41_000, -3),
      measure(88, 3_000, -3),
      measure(999, 42, 0)
    ]

    assert {:ok, object} =
             Normalizer.measure_group_object(
               measure_group(1, Enum.reverse(measures), %{
                 "modelid" => 1051,
                 "model" => nil,
                 "hash_deviceid" => "pseudonymous-device"
               }),
               @tz
             )

    assert object["producer"] == "apple_health"
    assert object["device_id"] == "pseudonymous-device"
    assert object["device_model"] == "model_id:1051"
    assert object["lineage_key"] == nil
    assert object["unmapped_count"] == 3

    assert Enum.map(object["payload"]["measures"], & &1["type"]) ==
             Enum.sort(Enum.map(measures, & &1["type"]))

    observed =
      Map.new(object["observations"], fn observation ->
        {observation["metric_id"],
         {observation["value"], observation["unit"], observation["method"]}}
      end)

    assert observed == %{
             "blood_pressure.diastolic" => {80.0, "mmHg", "device_sample"},
             "blood_pressure.systolic" => {120.0, "mmHg", "device_sample"},
             "body.body_fat" => {18.0, "percent", "device_sample"},
             "body.bone_mass" => {3.0, "kg", "device_sample"},
             "body.fat_free_mass" => {54.5, "kg", "device_sample"},
             "body.fat_mass" => {13.0, "kg", "device_sample"},
             "body.hydration" => {41.0, "kg", "device_sample"},
             "body.muscle_mass" => {30.0, "kg", "device_sample"},
             "body.temperature" => {36.7, "degC", "device_sample"},
             "body.weight" => {72.5, "kg", "device_sample"},
             "heart_rate.sample" => {0.0, "bpm", "device_sample"},
             "oxygen_saturation" => {97.5, "percent", "device_sample"},
             "skin.temperature" => {33.2, "degC", "device_sample"}
           }

    refute Map.has_key?(observed, "body.height")
    refute Enum.any?(Map.keys(observed), &String.starts_with?(&1, "hrv."))

    assert {:ok, legacy_model_key} =
             Normalizer.measure_group_object(
               measure_group(101, [measure(1, 72_500, -3)], %{
                 "model_id" => 1051,
                 "model" => nil
               }),
               @tz
             )

    assert legacy_model_key["producer"] == "apple_health"
    assert legacy_model_key["device_model"] == "model_id:1051"
  end

  test "missing stays absent while a measured zero remains selected" do
    group = measure_group(2, [measure(1, 0, 0)])

    assert {:ok, %{"status" => "projected"}} = ingest_measure_group(group)

    assert {:ok, %{"days" => [observed, missing]}} =
             Resolver.series("body.weight", "2026-06-20", "2026-06-21")

    assert %{
             "status" => "selected",
             "selected" => %{"value" => zero, "completeness" => "complete"}
           } = observed

    assert zero == 0

    assert %{"status" => "missing", "candidates" => []} = missing

    assert [legacy] =
             Mcp.Health.get_body_composition(%{
               "from" => "2026-06-20",
               "to" => "2026-06-20",
               "source" => "withings"
             })

    assert legacy["source_event_id"] == "withings-grp-2"
    assert legacy["weight_kg"] == 0.0
    assert legacy["body_fat_pct"] == nil
  end

  test "provider-managed compatibility namespaces reject generic mutations" do
    assert {:error, :provider_managed_source} =
             Mcp.Health.upsert_activity(%{"source" => "whoop"})

    assert {:error, :provider_managed_source} =
             Mcp.Health.upsert_biometric_daily(%{"source" => "whoop"})

    assert {:error, :provider_managed_source} =
             Mcp.Health.upsert_body_composition(%{"source" => "withings"})

    assert {:error, :provider_managed_source} =
             Mcp.Health.upsert_vital_measurement(%{"source" => "withings"})

    assert {:ok, _receipt} =
             ingest_measure_group(measure_group(21, [measure(1, 72_500, -3)]))

    assert [[id]] =
             query!("SELECT id FROM body_composition WHERE source_event_id = 'withings-grp-21'")

    assert {:ok, %{"dry_run" => true}} = Mcp.Health.delete_body_composition(id, false)
    assert {:error, :provider_managed_source} = Mcp.Health.delete_body_composition(id, true)

    assert [[1]] =
             query!(
               "SELECT COUNT(*) FROM body_composition WHERE source_event_id = 'withings-grp-21'"
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
  end

  test "duplicate scalar meastypes fail closed before evidence or compatibility writes" do
    duplicate = measure_group(3, [measure(1, 70_000, -3), measure(1, 71_000, -3)])

    assert {:error, "invalid_or_duplicate_measure"} =
             Normalizer.measure_group_object(duplicate, @tz)

    assert {:error, "invalid_or_duplicate_measure"} = ingest_measure_group(duplicate)
    assert [[0]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM body_composition WHERE source = 'withings'")
  end

  test "attrib is explicit and provider timezone determines measure day while sleep keeps wake-day" do
    late_utc = unix!("2026-06-21T01:30:00Z")

    assert {:ok, partial} =
             Normalizer.measure_group_object(
               measure_group(4, [measure(1, 80_000, -3)], %{
                 "attrib" => 1,
                 "date" => late_utc,
                 "timezone" => "America/Los_Angeles"
               }),
               @tz
             )

    assert partial["local_date"] == "2026-06-20"
    assert partial["timezone"] == "America/Los_Angeles"

    assert [%{"completeness" => "partial", "method" => "device_sample"}] =
             partial["observations"]

    assert {:ok, manual} =
             Normalizer.measure_group_object(
               measure_group(5, [measure(1, 80_000, -3)], %{
                 "attrib" => 2,
                 "hash_deviceid" => "must-not-be-retained"
               }),
               @tz
             )

    assert manual["producer"] == "manual"
    assert manual["device_id"] == ""

    assert [%{"method" => "manual", "completeness" => "complete"}] =
             manual["observations"]

    assert {:ok, sleep} =
             Normalizer.sleep_summary_object(
               sleep_summary(5, %{
                 "date" => "2026-06-21",
                 "timezone" => "America/Los_Angeles",
                 "startdate" => unix!("2026-06-21T05:00:00Z"),
                 "enddate" => unix!("2026-06-21T13:00:00Z")
               }),
               @tz
             )

    assert sleep["local_date"] == "2026-06-21"
    assert sleep["time_semantics"] == "sleep_day"

    assert [%{"local_date" => "2026-06-21", "time_semantics" => "sleep_day"}] =
             sleep["sessions"]
  end

  test "BP pulse, standalone HR, unknown compatibility, and one-to-many ownership stay compatible" do
    bp_group =
      measure_group(20, [
        measure(1, 72_500, -3),
        measure(9, 80, 0),
        measure(10, 120, 0),
        measure(11, 60, 0),
        measure(71, 367, -1),
        measure(999, 42, 0)
      ])

    assert {:ok, _} = ingest_measure_group(bp_group)
    assert {:ok, _} = ingest_measure_group(measure_group(21, [measure(11, 58, 0)]))

    assert [
             ["withings-grp-20-bodytemp", "body_temperature", nil, nil, nil, 36.7, nil],
             ["withings-grp-20-bp", "blood_pressure", 120.0, 80.0, 60.0, nil, nil],
             ["withings-grp-20-meas-999", "other", nil, nil, nil, nil, 42.0],
             ["withings-grp-21-hr", "heart_rate_spot", nil, nil, nil, nil, nil]
           ] =
             query!("""
             SELECT source_event_id, kind, systolic_mmhg, diastolic_mmhg,
                    pulse_rate_bpm, temperature_c, value
             FROM vital_measurements
             WHERE source = 'withings'
             ORDER BY source_event_id
             """)

    assert [[58.0]] =
             query!("""
             SELECT heart_rate_bpm FROM vital_measurements
             WHERE source_event_id = 'withings-grp-21-hr'
             """)

    refute Enum.any?(
             query!("SELECT source_event_id FROM vital_measurements"),
             &(&1 == ["withings-grp-20-hr"])
           )

    assert [[1]] =
             query!("""
             SELECT unmapped_count FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '20'
             """)

    assert [[999]] =
             query!("""
             SELECT json_extract(envelope_json, '$.payload.measures[5].type')
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '20'
             """)

    assert [[2]] =
             query!(
               "SELECT COUNT(*) FROM health_observations WHERE metric_id = 'heart_rate.sample'"
             )

    assert [[0]] =
             query!(
               "SELECT COUNT(*) FROM health_observations WHERE metric_id LIKE 'withings.meastype.%'"
             )

    assert [[4, 1]] =
             query!("""
             SELECT COUNT(*), COUNT(DISTINCT owner_key)
             FROM health_legacy_projection_ownership
             WHERE owner_key = 'withings.measure_group:20'
             """)

    assert [body] =
             Mcp.Health.get_body_composition(%{
               "from" => "2026-06-20",
               "to" => "2026-06-20",
               "source" => "withings"
             })

    assert body["source_event_id"] == "withings-grp-20"
    assert_in_delta body["weight_kg"], 72.5, 0.001

    assert length(
             Mcp.Health.get_vital_measurements(%{
               "from" => "2026-06-20",
               "to" => "2026-06-20",
               "source" => "withings"
             })
           ) == 4
  end

  test "sleep score stays namespaced and compatibility never invents Withings HRV" do
    summary =
      sleep_summary(30, %{
        "date" => "2026-06-21",
        "completed" => false,
        "startdate" => unix!("2026-06-20T21:30:00Z"),
        "enddate" => unix!("2026-06-21T05:00:00Z"),
        "data" => %{
          "asleepduration" => 27_000,
          "total_timeinbed" => 28_800,
          "sleep_efficiency" => 92,
          "hr_average" => 54,
          "sleep_score" => 70,
          "rmssd_start_avg" => 41,
          "rmssd_end_avg" => 47
        }
      })

    assert {:ok, %{"status" => "projected"}} = ingest_sleep_summary(summary)

    assert [["withings.sleep_score", 70.0, "partial"]] =
             query!("""
             SELECT assessment_id, value, completeness
             FROM health_provider_assessments
             """)

    assert [[0]] = query!("SELECT COUNT(*) FROM health_observations WHERE metric_id LIKE 'hrv.%'")

    assert {:ok, day} = Resolver.day("2026-06-21")

    assert %{"selected" => %{"value" => 70.0, "completeness" => "partial"}} =
             day["assessments"]["withings.sleep_score"]

    refute Map.has_key?(day["assessments"], "recovery_score")
    assert day["assessments"]["whoop.recovery_score"]["status"] == "missing"
    assert day["metrics"]["hrv.rmssd"]["status"] == "missing"
    assert day["metrics"]["hrv.sdnn"]["status"] == "missing"

    assert [legacy] =
             Mcp.Health.get_biometric_daily(%{
               "from" => "2026-06-21",
               "to" => "2026-06-21",
               "source" => "withings"
             })

    assert legacy["source_event_id"] == "withings-sleep-30"
    assert legacy["recovery_score"] == 70
    assert legacy["hrv_rmssd_ms"] == nil
    assert legacy["sleep_minutes"] == 450
    assert_in_delta legacy["sleep_efficiency"], 0.92, 0.001
  end

  test "exact replays ignore measure order and never rewrite compatibility rows" do
    group =
      measure_group(40, [measure(1, 72_500, -3), measure(6, 180, -1)], %{
        "modified" => 10
      })

    assert {:ok, first} = ingest_measure_group(group)

    query!(
      "UPDATE body_composition SET updated_at = 424242 WHERE source_event_id = 'withings-grp-40'"
    )

    reordered = Map.update!(group, "measures", &Enum.reverse/1)

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             ingest_measure_group(reordered)

    assert same_id == first["id"]

    assert [[424_242]] =
             query!(
               "SELECT updated_at FROM body_composition WHERE source_event_id = 'withings-grp-40'"
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
  end

  test "a provider revision removes obsolete child targets atomically" do
    initial =
      measure_group(50, [
        measure(1, 72_500, -3),
        measure(9, 80, 0),
        measure(10, 120, 0),
        measure(54, 98, 0)
      ])

    assert {:ok, _} = ingest_measure_group(initial)

    corrected =
      measure_group(50, [measure(1, 73_000, -3)], %{
        "modified" => 2
      })

    assert {:ok, %{"status" => "projected"}} = ingest_measure_group(corrected)

    assert [[73.0]] =
             query!(
               "SELECT weight_kg FROM body_composition WHERE source_event_id = 'withings-grp-50'"
             )

    assert [[0]] =
             query!(
               "SELECT COUNT(*) FROM vital_measurements WHERE source_event_id LIKE 'withings-grp-50-%'"
             )

    assert [[1]] =
             query!(
               "SELECT COUNT(*) FROM health_legacy_projection_ownership WHERE owner_key = 'withings.measure_group:50'"
             )

    assert [[1, "superseded", 0], [2, "projected", 1]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '50'
             ORDER BY revision
             """)

    assert [[1]] =
             query!("""
             SELECT COUNT(*)
             FROM health_observations observation
             JOIN health_source_objects object ON object.id = observation.source_object_id
             WHERE observation.metric_id = 'body.weight' AND object.is_current = 1
             """)
  end

  test "provider revisions reject stale upserts, equal-revision conflicts, and stale tombstones" do
    current =
      measure_group(55, [measure(1, 73_000, -3)], %{
        "modified" => 200
      })

    assert {:ok, %{"status" => "projected"}} = ingest_measure_group(current)

    stale =
      measure_group(55, [measure(1, 72_000, -3)], %{
        "modified" => 100
      })

    assert {:error, "stale_provider_revision"} = ingest_measure_group(stale)

    conflicting =
      measure_group(55, [measure(1, 74_000, -3)], %{
        "modified" => 200
      })

    assert {:error, "provider_revision_conflict"} = ingest_measure_group(conflicting)

    assert {:error, "stale_provider_revision"} =
             Normalizer.tombstone_measure_group(55, 199, connection_id: @connection_id)

    assert [[73.0]] =
             query!(
               "SELECT weight_kg FROM body_composition WHERE source_event_id = 'withings-grp-55'"
             )

    assert [[1, "200", 1]] =
             query!("""
             SELECT revision, provider_revision, is_current
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '55'
             """)

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
  end

  test "sleep intervals fail closed and missing completion state remains unknown" do
    reverse_interval =
      sleep_summary(56, %{
        "startdate" => unix!("2026-06-20T05:00:00Z"),
        "enddate" => unix!("2026-06-19T21:30:00Z")
      })

    assert {:error, "invalid_sleep_interval"} =
             Normalizer.sleep_summary_object(reverse_interval, @tz)

    assert {:error, "invalid_sleep_interval"} =
             sleep_summary(57, %{"enddate" => nil})
             |> Normalizer.sleep_summary_object(@tz)

    unknown_completion = sleep_summary(58) |> Map.delete("completed")
    assert {:ok, object} = Normalizer.sleep_summary_object(unknown_completion, @tz)

    assert Enum.all?(object["observations"], &(&1["completeness"] == "unknown"))
    assert Enum.all?(object["assessments"], &(&1["completeness"] == "unknown"))
    assert Enum.all?(object["sessions"], &(&1["completeness"] == "unknown"))
  end

  test "tombstones detect drift, roll back every deletion, and replay idempotently" do
    group =
      measure_group(60, [measure(1, 72_500, -3), measure(9, 80, 0), measure(10, 120, 0)])

    assert {:ok, _} = ingest_measure_group(group)

    query!(
      "UPDATE vital_measurements SET systolic_mmhg = 999 WHERE source_event_id = 'withings-grp-60-bp'"
    )

    assert {:error,
            %{
              "code" => "legacy_projection_drift",
              "receipt" => %{"status" => "failed", "failure_phase" => "projection"}
            }} = Normalizer.tombstone_measure_group(60, 2, connection_id: @connection_id)

    assert [[1]] =
             query!(
               "SELECT COUNT(*) FROM body_composition WHERE source_event_id = 'withings-grp-60'"
             )

    assert [[999.0]] =
             query!(
               "SELECT systolic_mmhg FROM vital_measurements WHERE source_event_id = 'withings-grp-60-bp'"
             )

    assert [[1, "projected", 1], [2, "accepted", 0]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '60'
             ORDER BY revision
             """)

    query!(
      "UPDATE vital_measurements SET systolic_mmhg = 120 WHERE source_event_id = 'withings-grp-60-bp'"
    )

    assert {:ok, %{"status" => "projected"} = projected} =
             Normalizer.tombstone_measure_group(60, 2, connection_id: @connection_id)

    assert [[0]] = query!("SELECT COUNT(*) FROM body_composition WHERE source = 'withings'")
    assert [[0]] = query!("SELECT COUNT(*) FROM vital_measurements WHERE source = 'withings'")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    assert [[2, "tombstoned", 1]] =
             query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '60' AND is_current = 1
             """)

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             Normalizer.tombstone_measure_group(60, 2, connection_id: @connection_id)

    assert same_id == projected["id"]
  end

  test "legacy backfill adopts exact reordered rows once without rewrites or events" do
    body_trigger = create_trigger!("health.body.measured")
    sleep_trigger = create_trigger!("health.biometric.recorded")
    {group, summary} = seed_exact_legacy_rows()

    query!(
      "UPDATE body_composition SET updated_at = 111111 WHERE source_event_id = 'withings-grp-70'"
    )

    query!(
      "UPDATE vital_measurements SET updated_at = 222222 WHERE source_event_id = 'withings-grp-70-bp'"
    )

    query!(
      "UPDATE biometric_daily SET updated_at = 333333 WHERE source_event_id = 'withings-sleep-70'"
    )

    assert fires_for(body_trigger) == []
    assert fires_for(sleep_trigger) == []

    assert {:ok, %{operation: :backfilled, processed_count: 2}} = run_backfill()

    assert [[111_111], [222_222], [333_333]] =
             query!("""
             SELECT updated_at FROM body_composition WHERE source_event_id = 'withings-grp-70'
             UNION ALL
             SELECT updated_at FROM vital_measurements WHERE source_event_id = 'withings-grp-70-bp'
             UNION ALL
             SELECT updated_at FROM biometric_daily WHERE source_event_id = 'withings-sleep-70'
             """)

    assert [[3]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")

    assert [["complete", 2, 0, nil]] =
             query!(
               "SELECT status, processed_count, error_count, last_error_code FROM health_provider_backfills"
             )

    assert fires_for(body_trigger) == []
    assert fires_for(sleep_trigger) == []

    assert {:ok, %{operation: :noop, processed_count: 2}} = run_backfill()
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert fires_for(body_trigger) == []
    assert fires_for(sleep_trigger) == []

    assert [legacy_body] = Mcp.Health.get_body_composition(%{"source" => "withings"})
    assert legacy_body["raw_payload"] |> Jason.decode!() |> Map.fetch!("grpid") == group["grpid"]

    assert [legacy_sleep] =
             Mcp.Health.get_biometric_daily(%{
               "from" => "2026-06-20",
               "to" => "2026-06-20",
               "source" => "withings"
             })

    assert legacy_sleep["raw_payload"] |> Jason.decode!() |> Map.fetch!("id") == summary["id"]

    seed_legacy_body(measure_group(71, [measure(1, 73_000, -3)]))

    assert {:ok, %{operation: :backfilled, processed_count: 3}} = run_backfill()
    assert [[4]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
    assert [[3]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert fires_for(body_trigger) == []
    assert fires_for(sleep_trigger) == []

    query!(
      "UPDATE body_composition SET weight_kg = 999 WHERE source_event_id = 'withings-grp-71'"
    )

    assert {:error, %{code: "legacy_projection_drift", error_count: 1}} = run_backfill()

    assert [[999.0]] =
             query!(
               "SELECT weight_kg FROM body_composition WHERE source_event_id = 'withings-grp-71'"
             )
  end

  test "legacy backfill treats equivalent whole-second timestamp encodings as the same instant" do
    group = measure_group(72, [measure(1, 72_500, -3), measure(11, 60, 0)])
    seed_legacy_body(group)

    Mcp.Health.upsert_vital_measurement(
      %{
        "source" => "withings",
        "source_event_id" => "withings-grp-72-hr",
        "measured_at" => "2026-06-20T07:00:00Z",
        "local_date" => "2026-06-20",
        "kind" => "heart_rate_spot",
        "heart_rate_bpm" => 60.0,
        "unit" => "bpm",
        "raw_payload" => group
      },
      provider_compatibility: true
    )

    query!(
      "UPDATE body_composition SET measured_at = ?, updated_at = 111111 WHERE source_event_id = ?",
      ["2026-06-20T07:00:00.000Z", "withings-grp-72"]
    )

    query!(
      "UPDATE vital_measurements SET updated_at = 222222 WHERE source_event_id = ?",
      ["withings-grp-72-hr"]
    )

    assert {:ok, %{operation: :backfilled, processed_count: 1}} = run_backfill()

    assert [["2026-06-20T07:00:00.000Z", 111_111]] =
             query!(
               "SELECT measured_at, updated_at FROM body_composition WHERE source_event_id = ?",
               ["withings-grp-72"]
             )

    assert [["2026-06-20T07:00:00Z", 222_222]] =
             query!(
               "SELECT measured_at, updated_at FROM vital_measurements WHERE source_event_id = ?",
               ["withings-grp-72-hr"]
             )

    assert [[2]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    assert {:ok, %{"status" => "projected"}} = ingest_measure_group(group)

    assert [["2026-06-20T07:00:00.000Z", 111_111]] =
             query!(
               "SELECT measured_at, updated_at FROM body_composition WHERE source_event_id = ?",
               ["withings-grp-72"]
             )

    assert [["2026-06-20T07:00:00Z", 222_222]] =
             query!(
               "SELECT measured_at, updated_at FROM vital_measurements WHERE source_event_id = ?",
               ["withings-grp-72-hr"]
             )

    assert {:ok, %{operation: :noop, processed_count: 1}} = run_backfill()
  end

  test "legacy backfill still rejects a real timestamp instant difference" do
    group = measure_group(73, [measure(1, 72_500, -3)])
    seed_legacy_body(group)

    query!(
      "UPDATE body_composition SET measured_at = ? WHERE source_event_id = ?",
      ["2026-06-20T07:00:00.001Z", "withings-grp-73"]
    )

    assert {:error, %{code: "legacy_projection_drift", processed_count: 0, error_count: 1}} =
             run_backfill()

    assert [["2026-06-20T07:00:00.001Z"]] =
             query!(
               "SELECT measured_at FROM body_composition WHERE source_event_id = ?",
               ["withings-grp-73"]
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
  end

  test "the one-time legacy to live representation transition may keep provider revision" do
    legacy =
      measure_group(75, [measure(1, 72_500, -3)], %{"modified" => 100})
      |> Map.delete("timezone")

    seed_legacy_body(legacy)
    assert {:ok, %{operation: :backfilled, processed_count: 1}} = run_backfill()

    live = Map.put(legacy, "timezone", @tz)
    assert {:ok, %{"status" => "projected"}} = ingest_measure_group(live)

    assert [[1, "legacy", 0], [2, "cloud_pull", 1]] =
             query!("""
             SELECT object.revision, batch.transport_kind, object.is_current
             FROM health_source_objects object
             JOIN health_ingest_batches batch ON batch.id = object.accepted_batch_id
             WHERE object.resource_kind = 'withings.measure_group' AND object.external_id = '75'
             ORDER BY object.revision
             """)
  end

  test "an exact first live replay anchors equal provider-revision conflicts" do
    group = measure_group(76, [measure(1, 72_500, -3)], %{"modified" => 100})

    seed_legacy_body(group)
    assert {:ok, %{operation: :backfilled, processed_count: 1}} = run_backfill()
    assert {:ok, %{"status" => "projected"}} = ingest_measure_group(group)

    changed = put_in(group, ["measures", Access.at(0), "value"], 73_000)
    assert {:error, "provider_revision_conflict"} = ingest_measure_group(changed)

    assert [[72.5]] =
             query!(
               "SELECT weight_kg FROM body_composition WHERE source_event_id = 'withings-grp-76'"
             )

    assert [[1]] =
             query!("""
             SELECT COUNT(*) FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = '76'
             """)
  end

  test "legacy backfill rejects conflicting raw revisions before adopting anything" do
    group =
      measure_group(80, [measure(1, 72_500, -3), measure(9, 80, 0), measure(10, 120, 0)])

    seed_legacy_body(group)

    conflicting =
      update_in(group, ["measures"], fn measures ->
        Enum.map(measures, fn
          %{"type" => 10} = measure -> Map.put(measure, "value", 121)
          measure -> measure
        end)
      end)

    seed_legacy_bp(conflicting, 80)

    assert {:error,
            %{
              code: "legacy_group_revision_conflict",
              processed_count: 0,
              error_count: 1
            }} = run_backfill()

    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    assert [["failed", "legacy_group_revision_conflict"]] =
             query!("SELECT status, last_error_code FROM health_provider_backfills")
  end

  defp ingest_measure_group(group) do
    Normalizer.ingest_measure_group(group, @tz, connection_id: @connection_id)
  end

  defp ingest_sleep_summary(summary) do
    Normalizer.ingest_sleep_summary(summary, @tz, connection_id: @connection_id)
  end

  defp run_backfill do
    Backfill.run(
      tz: @tz,
      connection_id: @connection_id,
      lock_trans: fn _lock, fun -> fun.() end
    )
  end

  defp seed_exact_legacy_rows do
    group =
      measure_group(70, [
        measure(1, 72_500, -3),
        measure(6, 180, -1),
        measure(9, 80, 0),
        measure(10, 120, 0),
        measure(11, 60, 0)
      ])

    seed_legacy_body(group)
    seed_legacy_bp(Map.update!(group, "measures", &Enum.reverse/1), 70)

    summary = sleep_summary(70)

    Mcp.Health.upsert_biometric_daily(
      %{
        "source" => "withings",
        "source_event_id" => "withings-sleep-70",
        "local_date" => summary["date"],
        "recovery_score" => summary["data"]["sleep_score"],
        "hrv_rmssd_ms" => nil,
        "rhr_bpm" => nil,
        "sleep_minutes" => 450,
        "sleep_efficiency" => 0.92,
        "strain" => nil,
        "total_kcal_24h" => nil,
        "raw_payload" => summary
      },
      suppress_events: true,
      provider_compatibility: true
    )

    {group, summary}
  end

  defp seed_legacy_body(group) do
    values = decoded_measures(group)

    Mcp.Health.upsert_body_composition(
      %{
        "source" => "withings",
        "source_event_id" => "withings-grp-#{group["grpid"]}",
        "measured_at" => iso!(group["date"]),
        "local_date" => "2026-06-20",
        "weight_kg" => values[1],
        "body_fat_pct" => values[6],
        "fat_free_mass_kg" => values[5],
        "fat_mass_kg" => values[8],
        "muscle_mass_kg" => values[76],
        "bone_mass_kg" => values[88],
        "hydration_kg" => values[77],
        "raw_payload" => group
      },
      suppress_events: true,
      provider_compatibility: true
    )
  end

  defp seed_legacy_bp(group, external_id) do
    values = decoded_measures(group)

    Mcp.Health.upsert_vital_measurement(
      %{
        "source" => "withings",
        "source_event_id" => "withings-grp-#{external_id}-bp",
        "measured_at" => iso!(group["date"]),
        "local_date" => "2026-06-20",
        "kind" => "blood_pressure",
        "systolic_mmhg" => values[10],
        "diastolic_mmhg" => values[9],
        "pulse_rate_bpm" => values[11],
        "temperature_c" => nil,
        "spo2_pct" => nil,
        "heart_rate_bpm" => nil,
        "glucose_mg_dl" => nil,
        "value" => nil,
        "unit" => nil,
        "notes" => nil,
        "raw_payload" => group
      },
      provider_compatibility: true
    )
  end

  defp decoded_measures(group) do
    Map.new(group["measures"], fn measure ->
      {measure["type"], measure["value"] * :math.pow(10, measure["unit"])}
    end)
  end

  defp measure_group(id, measures, overrides \\ %{}) do
    Map.merge(
      %{
        "grpid" => id,
        "date" => unix!("2026-06-20T07:00:00Z"),
        "modified" => 1,
        "timezone" => @tz,
        "attrib" => 0,
        "model" => "Body Comp",
        "hash_deviceid" => "device-hash",
        "measures" => measures
      },
      overrides
    )
  end

  defp sleep_summary(id, overrides \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "date" => "2026-06-20",
        "modified" => 1,
        "timezone" => @tz,
        "startdate" => unix!("2026-06-19T21:30:00Z"),
        "enddate" => unix!("2026-06-20T05:00:00Z"),
        "completed" => true,
        "model" => 32,
        "hash_deviceid" => "sleep-device-hash",
        "data" => %{
          "total_sleep_time" => 27_000,
          "total_timeinbed" => 28_800,
          "sleep_efficiency" => 92,
          "hr_average" => 54,
          "sleep_score" => 70
        }
      },
      overrides
    )
  end

  defp measure(type, value, unit), do: %{"type" => type, "value" => value, "unit" => unit}

  defp unix!(iso) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(iso)
    DateTime.to_unix(datetime)
  end

  defp iso!(unix) do
    {:ok, datetime} = DateTime.from_unix(unix)
    DateTime.to_iso8601(datetime)
  end

  defp create_trigger!(topic) do
    subject = Mcp.Triggers.Topics.get(topic)["subject"]

    {:ok, trigger} =
      Mcp.Triggers.create(%{
        name: "withings-normalized-#{System.unique_integer([:positive])}",
        event_topic: topic,
        action: "echo",
        payload_template: "{{#{subject}}}"
      })

    trigger
  end

  defp fires_for(trigger) do
    all_enqueued(worker: Mcp.Triggers.FireJob)
    |> Enum.filter(&(&1.args["trigger_id"] == trigger["id"]))
  end

  defp query!(sql, params \\ []), do: Repo.query!(sql, params).rows

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
