defmodule Mcp.Health.AppleHealth.AdapterTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import Mcp.ToolHelpers

  alias Mcp.Health.AppleHealth.Adapter
  alias Mcp.Health.{Ingest, ProjectionWorker, Resolver}
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @installation_id "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @second_installation_id "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
  @quantity_uuid "11111111-1111-4111-8111-111111111111"
  @workout_uuid "22222222-2222-4222-8222-222222222222"
  @sleep_uuid "33333333-3333-4333-8333-333333333333"
  @repo_query_event [:mcp, :repo, :query]

  setup do
    owners =
      for repo <- [Repo, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_enqueue = Application.get_env(:mcp, :apple_health_projection_enqueue)

    on_exit(fn ->
      restore_env(:apple_health_projection_enqueue, previous_enqueue)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "submission returns a durable accepted receipt and projects only in the worker" do
    batch = batch("batch-1", [heart_rate()])

    assert {:ok,
            %{
              "id" => batch_id,
              "status" => "accepted",
              "operation" => "accepted",
              "queue_state" => "queued",
              "connector" => "apple_health",
              "transport_kind" => "device_push"
            }} = Adapter.submit_batch(@installation_id, batch)

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "heart_rate.sample",
               from: "2026-08-02",
               to: "2026-08-02",
               connector: "apple_health"
             })

    assert [job] = all_enqueued(worker: ProjectionWorker)
    assert job.args == %{"batch_id" => batch_id}
    refute Jason.encode!(job.args) =~ "72"
    refute Jason.encode!(job.args) =~ @quantity_uuid

    assert :ok = ProjectionWorker.perform(%Oban.Job{args: job.args})

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "selected",
                  "selected" => %{
                    "value" => 72.0,
                    "unit" => "bpm",
                    "method" => "device_sample",
                    "completeness" => "unknown",
                    "source" => %{
                      "connector" => "apple_health",
                      "transport_kinds" => ["device_push"],
                      "producer" => "apple"
                    }
                  }
                }
              ]
            }} = Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "selected",
                  "selected" => %{
                    "value" => 72.0,
                    "source" => %{
                      "connector" => "apple_health",
                      "producer" => "apple",
                      "transport_kinds" => ["device_push"]
                    }
                  }
                }
              ]
            }} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "heart_rate.sample",
               from: "2026-08-02",
               to: "2026-08-02",
               connector: "apple_health"
             })

    assert [["apple_health", connection_id]] =
             query!("SELECT connector, connection_id FROM health_source_instances")

    assert String.starts_with?(connection_id, "account:")
    refute connection_id =~ "aaaaaaaa"

    assert [["installation:" <> transport_digest]] =
             query!("SELECT transport_ref FROM health_ingest_batches")

    assert byte_size(transport_digest) == 64
    refute transport_digest =~ "aaaaaaaa"

    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events")
    assert [[0]] = query!("SELECT COUNT(*) FROM biometric_daily")
    assert [[0]] = query!("SELECT COUNT(*) FROM body_composition")
    assert [[0]] = query!("SELECT COUNT(*) FROM vital_measurements")

    for {tool, params} <- [
          {Tools.HealthGetActivityEvents,
           %{source: "apple_health", from: "2026-08-02", to: "2026-08-02"}},
          {Tools.HealthGetBiometricDaily,
           %{source: "apple_health", from: "2026-08-02", to: "2026-08-02"}},
          {Tools.HealthGetVitalMeasurements,
           %{source: "apple_health", from: "2026-08-02", to: "2026-08-02"}}
        ] do
      assert {:ok, %{"count" => 0}} = call_tool(tool, params)
    end

    assert {:ok,
            %{
              "id" => ^batch_id,
              "status" => "projected",
              "operation" => "duplicate",
              "queue_state" => "not_needed"
            }} = Adapter.submit_batch(@installation_id, batch)

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_observations")
  end

  test "same batch id with different content fails closed" do
    assert {:ok, first} = Adapter.submit_batch(@installation_id, batch("same-id", [heart_rate()]))
    assert first["status"] == "accepted"

    changed = put_in(heart_rate(), ["value"], 73)

    assert {:error, "idempotency_conflict"} =
             Adapter.submit_batch(@installation_id, batch("same-id", [changed]))

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "reinstallations share one logical store while preserving transport lineage and deletes" do
    first_record =
      heart_rate()
      |> put_in(["device"], %{
        "local_identifier" => "first-install-local-id",
        "model" => "Apple Watch"
      })

    second_record =
      put_in(first_record, ["device", "local_identifier"], "second-install-local-id")

    assert {:ok, first} =
             Adapter.submit_batch(@installation_id, batch("first-install", [first_record]))

    assert :ok = perform(first)

    assert {:ok, second} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("second-install", [second_record])
             )

    assert :ok = perform(second)

    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_instances")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[2]] = query!("SELECT COUNT(DISTINCT transport_ref) FROM health_ingest_batches")

    deleted = %{
      "kind" => "deleted",
      "uuid" => @quantity_uuid,
      "object_kind" => "quantity"
    }

    assert {:ok, tombstone} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("second-install-delete", [deleted])
             )

    assert :ok = perform(tombstone)

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert [[1, "superseded", 0], [2, "tombstoned", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE external_id = ? ORDER BY revision",
               [@quantity_uuid]
             )
  end

  test "one invalid Apple record rejects the whole batch before durable acceptance" do
    invalid =
      heart_rate()
      |> Map.put("uuid", "22222222-2222-4222-8222-222222222222")
      |> Map.put("unit", "Hz")

    assert {:error, "invalid_quantity_unit"} =
             Adapter.submit_batch(
               @installation_id,
               batch("atomic-rejection", [heart_rate(), invalid])
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
    refute_enqueued(worker: ProjectionWorker)
  end

  test "source-controlled sync identifiers never reach durable envelopes in cleartext" do
    marker = "private-account-row-314159"

    record =
      heart_rate()
      |> put_in(["metadata", "sync_identifier"], marker)
      |> put_in(["metadata", "sync_version"], 7)

    assert {:ok, %{"status" => "accepted"}} =
             Adapter.submit_batch(@installation_id, batch("hashed-sync-identifier", [record]))

    assert [[envelope]] = query!("SELECT envelope_json FROM health_source_objects")
    refute envelope =~ marker

    decoded = Jason.decode!(envelope)

    assert get_in(decoded, ["payload", "metadata", "sync_identifier_hash"]) =~
             ~r/\A[0-9a-f]{64}\z/

    refute Map.has_key?(get_in(decoded, ["payload", "metadata"]), "sync_identifier")
  end

  test "retry repairs a queue handoff failure without accepting duplicate evidence" do
    Application.put_env(:mcp, :apple_health_projection_enqueue, fn _batch_id ->
      {:error, :queue_unavailable}
    end)

    batch = batch("queue-repair", [heart_rate()])

    assert {:error,
            %{
              "code" => "projection_queue_unavailable",
              "receipt" => %{
                "id" => batch_id,
                "status" => "accepted",
                "queue_state" => "deferred"
              }
            }} = Adapter.submit_batch(@installation_id, batch)

    parent = self()

    Application.put_env(:mcp, :apple_health_projection_enqueue, fn queued_batch_id ->
      send(parent, {:queued, queued_batch_id})
      :ok
    end)

    assert {:ok,
            %{
              "id" => ^batch_id,
              "status" => "accepted",
              "operation" => "duplicate",
              "queue_state" => "queued"
            }} = Adapter.submit_batch(@installation_id, batch)

    assert_received {:queued, ^batch_id}
    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "HealthKit UUID corrections conflict while explicit deleted objects tombstone idempotently" do
    assert {:ok, first} = Adapter.submit_batch(@installation_id, batch("upsert", [heart_rate()]))
    assert :ok = perform(first)

    assert {:error, "source_revision_conflict"} =
             Adapter.submit_batch(
               @installation_id,
               batch("illegal-mutation", [Map.put(heart_rate(), "value", 90)])
             )

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 72.0}}]}} =
             Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    # A later batch that simply omits the UUID cannot delete it.
    assert {:ok, unknown} =
             Adapter.submit_batch(@installation_id, batch("omission", [unknown_quantity()]))

    assert :ok = perform(unknown)

    assert {:ok, %{"days" => [%{"status" => "selected"}]}} =
             Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    deleted = %{
      "kind" => "deleted",
      "uuid" => @quantity_uuid,
      "object_kind" => "quantity"
    }

    assert {:ok, tombstone} =
             Adapter.submit_batch(@installation_id, batch("delete", [deleted]))

    assert :ok = perform(tombstone)

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert {:ok, %{"id" => tombstone_id, "operation" => "duplicate"}} =
             Adapter.submit_batch(@installation_id, batch("delete", [deleted]))

    assert tombstone_id == tombstone["id"]

    assert {:ok, %{"id" => original_id, "operation" => "duplicate"}} =
             Adapter.submit_batch(@installation_id, batch("upsert", [heart_rate()]))

    assert original_id == first["id"]

    assert {:error,
            %{
              "code" => "source_object_tombstoned",
              "revision_hints" => [%{"ordinal" => 0, "disposition" => "tombstoned"}]
            }} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("post-delete-upsert", [heart_rate()])
             )

    assert [[1, "superseded", 0], [2, "tombstoned", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE external_id = ? ORDER BY revision",
               [@quantity_uuid]
             )
  end

  test "unknown Apple types remain evidence but never create an EAV metric" do
    assert {:ok, receipt} =
             Adapter.submit_batch(@installation_id, batch("unknown", [unknown_quantity()]))

    assert :ok = perform(receipt)

    assert %{
             "status" => "projected",
             "object_count" => 1,
             "projected_count" => 1,
             "unmapped_count" => 1
           } = Ingest.get_receipt(receipt["id"])

    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_observations")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_daily_projections")
  end

  test "condensed samples cannot skew a daily average" do
    regular = heart_rate() |> Map.put("value", 70)

    condensed =
      heart_rate()
      |> Map.put("uuid", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
      |> Map.put("value", 100)
      |> Map.put("count", 120)

    assert {:ok, receipt} =
             Adapter.submit_batch(@installation_id, batch("condensed", [regular, condensed]))

    assert :ok = perform(receipt)

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 70.0}}]}} =
             Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert [[1]] = query!("SELECT COUNT(*) FROM health_observations")
    assert Ingest.get_receipt(receipt["id"])["unmapped_count"] == 1
  end

  test "count-one v1 and v2 share one immutable source object without a revision conflict" do
    record = heart_rate()

    assert {:ok, first} =
             Adapter.submit_batch(@installation_id, batch("count-one-v1", [record]))

    assert :ok = perform(first)

    assert {:ok,
            %{
              "object_revisions" => [
                %{"ordinal" => 0, "revision" => 1, "disposition" => "head"}
              ]
            } = second} =
             Adapter.submit_batch(@installation_id, batch("count-one-v2", [record], 2))

    assert :ok = perform(second)

    assert [[1, 1, "projected", 1]] =
             query!(
               "SELECT revision, mapping_version, projection_state, is_current FROM health_source_objects"
             )

    assert [[2, 1]] =
             query!(
               "SELECT COUNT(*), COUNT(DISTINCT source_object_id) FROM health_ingest_batch_objects"
             )

    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
  end

  test "wire v2 raw timezone enriches an immutable v1 object without changing source identity" do
    v1 =
      heart_rate()
      |> Map.put("metadata", %{"time_zone" => "Europe/Berlin"})

    assert {:ok, first} =
             Adapter.submit_batch(@installation_id, batch("timezone-v1", [v1]))

    assert :ok = perform(first)

    v2 =
      put_in(v1, ["metadata", "raw_time_zone"], "Europe/Berlin")

    assert {:ok, second} =
             Adapter.submit_batch(@installation_id, batch("timezone-v2", [v2], 2))

    assert :ok = perform(second)

    assert [
             [1, 1, "superseded", 0, source_hash, _v1_envelope],
             [1, 2, "projected", 1, enriched_source_hash, v2_envelope]
           ] =
             query!(
               "SELECT revision, mapping_version, projection_state, is_current, source_hash, envelope_json FROM health_source_objects ORDER BY mapping_version"
             )

    assert enriched_source_hash == source_hash

    assert get_in(Jason.decode!(v2_envelope), ["payload", "metadata", "raw_time_zone"]) ==
             "Europe/Berlin"
  end

  test "schema-one sleep replay stays byte-compatible while schema two upgrades its mapping" do
    record = sleep_session()
    legacy_batch = batch("sleep-schema-one-replay", [record], 1)

    assert {:ok, first} = Adapter.submit_batch(@installation_id, legacy_batch)
    assert :ok = perform(first)

    assert [[1, 1, legacy_source_hash, legacy_envelope]] =
             query!(
               "SELECT revision, mapping_version, source_hash, envelope_json FROM health_source_objects"
             )

    assert Enum.all?(
             get_in(Jason.decode!(legacy_envelope), ["payload", "segments"]),
             &Map.has_key?(&1, "canonical_label")
           )

    assert {:ok, upgraded} =
             Adapter.submit_batch(
               @installation_id,
               batch("sleep-schema-two-upgrade", [record], 2)
             )

    assert :ok = perform(upgraded)

    assert [
             [1, 1, ^legacy_source_hash, "superseded", 0, _legacy_envelope],
             [1, 2, ^legacy_source_hash, "projected", 1, upgraded_envelope]
           ] =
             query!(
               "SELECT revision, mapping_version, source_hash, projection_state, is_current, envelope_json FROM health_source_objects ORDER BY mapping_version"
             )

    assert Enum.all?(
             get_in(Jason.decode!(upgraded_envelope), ["payload", "segments"]),
             &(not Map.has_key?(&1, "canonical_label"))
           )

    assert {:ok,
            %{
              "id" => replay_id,
              "operation" => "duplicate",
              "queue_state" => "not_needed"
            }} = Adapter.submit_batch(@installation_id, legacy_batch)

    assert replay_id == first["id"]
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "wire v2 enriches an existing condensed v1 UUID once and rejects divergent series" do
    condensed =
      heart_rate()
      |> Map.put("count", 2)
      |> Map.put("end_at", "2026-08-02T10:02:00+02:00")

    assert {:ok, first} =
             Adapter.submit_batch(
               @installation_id,
               batch("quantity-series-v1", [condensed])
             )

    assert :ok = perform(first)

    series = [
      quantity_series_point(
        70,
        "2026-08-02T10:00:00+02:00",
        "2026-08-02T10:01:00+02:00"
      ),
      quantity_series_point(
        74,
        "2026-08-02T10:01:00+02:00",
        "2026-08-02T10:02:00+02:00"
      )
    ]

    enriched = Map.put(condensed, "series", series)

    assert {:ok,
            %{
              "object_revisions" => [
                %{"ordinal" => 0, "revision" => 1, "disposition" => "head"}
              ]
            } = second} =
             Adapter.submit_batch(
               @installation_id,
               batch("quantity-series-v2", [enriched], 2)
             )

    assert :ok = perform(second)

    assert [
             [1, 1, "superseded", 0, source_hash, v1_envelope],
             [1, 2, "projected", 1, enriched_source_hash, v2_envelope]
           ] =
             query!(
               "SELECT revision, mapping_version, projection_state, is_current, source_hash, envelope_json FROM health_source_objects ORDER BY mapping_version"
             )

    assert enriched_source_hash == source_hash

    refute get_in(Jason.decode!(v1_envelope), ["payload", "series"])

    assert get_in(Jason.decode!(v2_envelope), ["payload", "series"]) == [
             %{
               "value" => 70,
               "start_at" => "2026-08-02T08:00:00Z",
               "end_at" => "2026-08-02T08:01:00Z"
             },
             %{
               "value" => 74,
               "start_at" => "2026-08-02T08:01:00Z",
               "end_at" => "2026-08-02T08:02:00Z"
             }
           ]

    divergent = put_in(enriched, ["series", Access.at(1), "value"], 75)

    assert {:error, "idempotency_conflict"} =
             Adapter.submit_batch(
               @installation_id,
               batch("quantity-series-v2", [divergent], 2)
             )

    assert {:error, "mapping_nondeterminism"} =
             Adapter.submit_batch(
               @installation_id,
               batch("quantity-series-v2-divergent", [divergent], 2)
             )

    assert [[2]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
  end

  test "wire v2 quantity series accepts its cap through ingest and rejects above it" do
    point =
      quantity_series_point(
        72,
        "2026-08-02T10:00:00+02:00",
        "2026-08-02T10:00:00+02:00"
      )

    record =
      heart_rate()
      |> Map.put("count", 5_000)
      |> Map.put("series", List.duplicate(point, 5_000))

    assert {:ok, %{"status" => "accepted", "object_count" => 1}} =
             Adapter.submit_batch(
               @installation_id,
               batch("quantity-series-at-cap", [record], 2)
             )

    assert [[envelope]] =
             query!(
               "SELECT envelope_json FROM health_source_objects WHERE external_id = ?",
               [@quantity_uuid]
             )

    assert byte_size(envelope) <= 750_000
    assert length(get_in(Jason.decode!(envelope), ["payload", "series"])) == 5_000

    assert {:error, "invalid_quantity_series"} =
             Adapter.submit_batch(
               @installation_id,
               batch(
                 "quantity-series-above-cap",
                 [
                   record
                   |> Map.put("count", 5_001)
                   |> Map.update!("series", &[point | &1])
                 ],
                 2
               )
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "workout activities accept the common safe cap through ingest and reject above it" do
    activities = Enum.map(1..3_000, &indexed_workout_activity/1)
    record = workout() |> Map.put("activities", activities)

    assert {:ok, %{"status" => "accepted", "object_count" => 1}} =
             Adapter.submit_batch(
               @installation_id,
               batch("workout-activities-at-cap", [record], 2)
             )

    assert [[envelope]] =
             query!(
               "SELECT envelope_json FROM health_source_objects WHERE external_id = ?",
               [@workout_uuid]
             )

    assert byte_size(envelope) <= 750_000
    assert length(get_in(Jason.decode!(envelope), ["payload", "activities"])) == 3_000

    assert {:error, "invalid_workout_activities"} =
             Adapter.submit_batch(
               @installation_id,
               batch(
                 "workout-activities-above-cap",
                 [
                   Map.update!(record, "activities", fn activities ->
                     activities ++ [indexed_workout_activity(3_001)]
                   end)
                 ],
                 2
               )
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "wire v2 persists heterogeneous raw sleep evidence and tombstones one exact sample" do
    apple = raw_sleep_sample()

    other =
      raw_sleep_sample(%{
        "uuid" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "value" => "HKCategoryValueSleepAnalysisAsleepCore",
        "source" => source("com.example.sleep"),
        "device" => %{"manufacturer" => "Example", "model" => "Sleep Sensor"}
      })

    assert {:ok, receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("raw-sleep-v2", [apple, other], 2)
             )

    assert :ok = perform(receipt)

    assert [[2]] =
             query!(
               "SELECT COUNT(*) FROM health_source_objects WHERE resource_kind = 'apple_health.sleep_sample' AND is_current = 1"
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM health_sessions")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_observations")

    tombstone = %{
      "kind" => "deleted",
      "uuid" => apple["uuid"],
      "object_kind" => "sleep_sample"
    }

    assert {:error, "invalid_tombstone"} =
             Adapter.submit_batch(
               @installation_id,
               batch("raw-sleep-delete-v1", [tombstone])
             )

    assert {:ok, deleted} =
             Adapter.submit_batch(
               @installation_id,
               batch("raw-sleep-delete-v2", [tombstone], 2)
             )

    assert :ok = perform(deleted)

    assert [[1, "superseded", 0], [2, "tombstoned", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE resource_kind = 'apple_health.sleep_sample' AND external_id = ? ORDER BY revision",
               [apple["uuid"]]
             )

    assert [[1, "projected", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE resource_kind = 'apple_health.sleep_sample' AND external_id = ?",
               [other["uuid"]]
             )
  end

  test "shared ExternalUUID creates an explicit lineage conflict instead of a silent average" do
    first =
      heart_rate()
      |> Map.put("value", 60)
      |> put_in(["metadata", "external_uuid"], "upstream-row-42")

    second =
      first
      |> Map.put("uuid", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
      |> Map.put("value", 100)

    assert {:ok, receipt} =
             Adapter.submit_batch(@installation_id, batch("external-lineage", [first, second]))

    assert :ok = perform(receipt)

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "conflict",
                  "conflict_reason" => "same_origin_claim",
                  "candidates" => candidates
                }
              ]
            }} = Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert [
             %{
               "value" => nil,
               "resolution_state" => "lineage_conflict",
               "lineage_conflict_group_count" => 1,
               "input_count" => 2
             }
           ] = candidates
  end

  test "workout statistics advance only from the observed server revision" do
    assert {:ok,
            %{
              "object_revisions" => [
                %{"ordinal" => 0, "revision" => first_revision, "disposition" => "head"}
              ]
            } = first} =
             Adapter.submit_batch(@installation_id, batch("workout-v1", [workout()]))

    assert :ok = perform(first)

    revised =
      workout()
      |> Map.put("base_revision", first_revision)
      |> put_in(["total_energy", "value"], 450.0)

    assert {:ok, second} =
             Adapter.submit_batch(@installation_id, batch("workout-v2", [revised]))

    assert :ok = perform(second)

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 450.0}}]}} =
             Resolver.series("activity.active_energy", "2026-08-02", "2026-08-02")

    assert [[1, "superseded", 0], [2, "projected", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE external_id = ? ORDER BY revision",
               [@workout_uuid]
             )

    assert {:ok, %{"id" => first_id, "operation" => "duplicate"}} =
             Adapter.submit_batch(@installation_id, batch("workout-v1", [workout()]))

    assert first_id == first["id"]
  end

  test "a fresh installation must first synchronize current composite content" do
    assert {:ok,
            %{
              "object_revisions" => [
                %{"ordinal" => 0, "revision" => first_revision, "disposition" => "head"}
              ]
            } = first} =
             Adapter.submit_batch(@installation_id, batch("base-v1", [workout()]))

    assert :ok = perform(first)

    current =
      workout()
      |> Map.put("base_revision", first_revision)
      |> put_in(["total_energy", "value"], 450.0)

    assert {:ok,
            %{
              "object_revisions" => [
                %{"ordinal" => 0, "revision" => second_revision, "disposition" => "head"}
              ]
            } = second} =
             Adapter.submit_batch(@installation_id, batch("base-v2", [current]))

    assert :ok = perform(second)

    unseen_change =
      current
      |> Map.put("base_revision", 0)
      |> put_in(["total_energy", "value"], 475.0)

    assert {:error,
            %{
              "code" => "stale_base_revision",
              "revision_hints" => [
                %{
                  "ordinal" => 0,
                  "expected_base_revision" => expected_base_revision,
                  "disposition" => "reread_and_retry"
                }
              ]
            }} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("fresh-install-unseen-change", [unseen_change])
             )

    assert expected_base_revision == second_revision

    synchronized = Map.put(current, "base_revision", 0)

    assert {:ok,
            %{
              "object_revisions" => [
                %{
                  "ordinal" => 0,
                  "revision" => synchronized_revision,
                  "disposition" => "head"
                }
              ]
            } = synchronized_receipt} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("fresh-install-current", [synchronized])
             )

    assert :ok = perform(synchronized_receipt)

    assert {:ok, third} =
             Adapter.submit_batch(
               @second_installation_id,
               batch(
                 "fresh-install-v3",
                 [Map.put(unseen_change, "base_revision", synchronized_revision)]
               )
             )

    assert :ok = perform(third)

    historical = Map.put(workout(), "base_revision", 0)

    assert {:error,
            %{
              "code" => "stale_base_revision",
              "revision_hints" => [
                %{
                  "ordinal" => 0,
                  "expected_base_revision" => 3,
                  "disposition" => "reread_and_retry"
                }
              ]
            }} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("historical-a-after-b", [historical])
             )

    assert {:ok,
            %{
              "id" => original_id,
              "operation" => "duplicate",
              "object_revisions" => [
                %{"ordinal" => 0, "revision" => 1, "disposition" => "historical"}
              ]
            }} = Adapter.submit_batch(@installation_id, batch("base-v1", [workout()]))

    assert original_id == first["id"]

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 475.0}}]}} =
             Resolver.series("activity.active_energy", "2026-08-02", "2026-08-02")

    assert [[3]] = query!("SELECT MAX(revision) FROM health_source_objects")
  end

  test "a mixed batch reports only the stale composite record that caused its rollback" do
    assert {:ok, first} =
             Adapter.submit_batch(@installation_id, batch("mixed-base-v1", [workout()]))

    current =
      workout()
      |> Map.put("base_revision", 1)
      |> put_in(["total_energy", "value"], 450.0)

    assert {:ok, _second} =
             Adapter.submit_batch(@installation_id, batch("mixed-base-v2", [current]))

    unrelated_quantity =
      heart_rate()
      |> Map.put("uuid", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")

    stale_workout =
      current
      |> Map.put("base_revision", 0)
      |> put_in(["total_energy", "value"], 475.0)

    assert {:error,
            %{
              "code" => "stale_base_revision",
              "revision_hints" => [
                %{
                  "ordinal" => 1,
                  "expected_base_revision" => 2,
                  "disposition" => "reread_and_retry"
                }
              ]
            }} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("mixed-stale", [unrelated_quantity, stale_workout])
             )

    assert [[0]] =
             query!(
               "SELECT COUNT(*) FROM health_source_objects WHERE external_id = ?",
               [unrelated_quantity["uuid"]]
             )

    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")

    assert first["object_revisions"] == [
             %{"ordinal" => 0, "revision" => 1, "disposition" => "head"}
           ]
  end

  test "a 500-record conflict has constant Health query count and one revision hint" do
    assert {:ok, _first} =
             Adapter.submit_batch(@installation_id, batch("query-base-v1", [workout()]))

    current =
      workout()
      |> Map.put("base_revision", 1)
      |> put_in(["total_energy", "value"], 450.0)

    assert {:ok, _second} =
             Adapter.submit_batch(@installation_id, batch("query-base-v2", [current]))

    stale_workout =
      current
      |> Map.put("base_revision", 0)
      |> put_in(["total_energy", "value"], 475.0)

    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler_id,
               @repo_query_event,
               &__MODULE__.forward_health_query/4,
               {self(), Repo}
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    expected_error =
      {:error,
       %{
         "code" => "stale_base_revision",
         "revision_hints" => [
           %{
             "ordinal" => 0,
             "expected_base_revision" => 2,
             "disposition" => "reread_and_retry"
           }
         ]
       }}

    assert ^expected_error =
             Adapter.submit_batch(
               @second_installation_id,
               batch("query-single-stale", [stale_workout])
             )

    single_record_queries = take_health_queries()

    unrelated_quantities = Enum.map(1..499, &indexed_heart_rate/1)

    assert ^expected_error =
             Adapter.submit_batch(
               @second_installation_id,
               batch("query-500-stale", [stale_workout | unrelated_quantities])
             )

    five_hundred_record_queries = take_health_queries()

    assert single_record_queries != []
    assert length(five_hundred_record_queries) == length(single_record_queries)
    assert length(five_hundred_record_queries) <= 10
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
  end

  test "non-finite-scale workout totals reject the entire batch before acceptance" do
    second =
      workout()
      |> Map.put("uuid", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
      |> put_in(
        ["activities", Access.at(0), "uuid"],
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
      )

    records =
      Enum.map([workout(), second], fn record ->
        put_in(record, ["total_energy", "value"], 1.0e308)
      end)

    assert {:error, "invalid_workout_total"} =
             Adapter.submit_batch(@installation_id, batch("overflow", records))

    assert [[0]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "sleep stage deletion is represented by recomposition and parent deletion" do
    assert {:ok, first} =
             Adapter.submit_batch(@installation_id, batch("sleep-v1", [sleep_session()]))

    assert :ok = perform(first)

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 480.0}}]}} =
             Resolver.series("sleep.duration", "2026-08-02", "2026-08-02")

    recomposed =
      sleep_session()
      |> Map.put("base_revision", 1)
      |> update_in(["segments"], fn [_deleted_stage, remaining_stage] -> [remaining_stage] end)

    assert {:ok, second} =
             Adapter.submit_batch(@installation_id, batch("sleep-v2", [recomposed]))

    assert :ok = perform(second)

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("sleep.duration", "2026-08-02", "2026-08-02")

    assert {:error,
            %{
              "code" => "stale_base_revision",
              "revision_hints" => [
                %{
                  "ordinal" => 0,
                  "expected_base_revision" => 2,
                  "disposition" => "reread_and_retry"
                }
              ]
            }} = Adapter.submit_batch(@installation_id, batch("sleep-stale", [sleep_session()]))

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("sleep.duration", "2026-08-02", "2026-08-02")

    parent_delete = %{
      "kind" => "deleted",
      "uuid" => @sleep_uuid,
      "object_kind" => "sleep_session"
    }

    assert {:ok, deleted} =
             Adapter.submit_batch(@installation_id, batch("sleep-delete", [parent_delete]))

    assert :ok = perform(deleted)

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("sleep.in_bed_duration", "2026-08-02", "2026-08-02")

    assert {:error,
            %{
              "code" => "source_object_tombstoned",
              "revision_hints" => [%{"ordinal" => 0, "disposition" => "tombstoned"}]
            }} =
             Adapter.submit_batch(
               @installation_id,
               batch("sleep-stale-after-delete", [Map.put(recomposed, "base_revision", 3)])
             )

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("sleep.in_bed_duration", "2026-08-02", "2026-08-02")
  end

  test "direct-provider and HealthKit-mirror evidence remains separate without fuzzy dedupe" do
    mirror =
      heart_rate()
      |> Map.put("source", source("com.example.garmin"))
      |> Map.put("value", 63)

    assert {:ok, apple_receipt} =
             Adapter.submit_batch(@installation_id, batch("mirror", [mirror]))

    assert :ok = perform(apple_receipt)

    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => %{
                 "connector" => "garmin",
                 "connection_id" => "account:garmin-test",
                 "transport_kind" => "cloud_pull"
               },
               "idempotency_key" => "garmin-direct",
               "schema_version" => 1,
               "objects" => [
                 %{
                   "resource_kind" => "garmin.heart_rate",
                   "external_id" => "native-1",
                   "revision" => 1,
                   "producer" => "garmin",
                   "device_id" => "watch",
                   "started_at" => "2026-08-02T08:00:00Z",
                   "ended_at" => "2026-08-02T08:00:00Z",
                   "local_date" => "2026-08-02",
                   "time_semantics" => "instant",
                   "payload" => %{"native_id" => "native-1"},
                   "observations" => [
                     %{
                       "key" => "value",
                       "metric_id" => "heart_rate.sample",
                       "value" => 63,
                       "unit" => "bpm",
                       "method" => "device_sample",
                       "completeness" => "unknown"
                     }
                   ]
                 }
               ]
             })

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "conflict",
                  "conflict_reason" => "multiple_candidates",
                  "candidates" => candidates
                }
              ]
            }} = Resolver.series("heart_rate.sample", "2026-08-02", "2026-08-02")

    assert length(candidates) == 2
    assert Enum.map(candidates, & &1["value"]) == [63.0, 63.0]

    assert candidates |> Enum.map(&get_in(&1, ["source", "connector"])) |> Enum.sort() ==
             ["apple_health", "garmin"]
  end

  test "SDNN projects independently and cannot populate RMSSD" do
    sdnn = %{
      heart_rate()
      | "type" => "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
        "value" => 41.5,
        "unit" => "ms"
    }

    assert {:ok, receipt} = Adapter.submit_batch(@installation_id, batch("sdnn", [sdnn]))
    assert :ok = perform(receipt)

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 41.5, "method" => "sdnn"}}]}} =
             Resolver.series("hrv.sdnn", "2026-08-02", "2026-08-02")

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("hrv.rmssd", "2026-08-02", "2026-08-02")
  end

  test "worker exposes bounded codes and never retries a permanent invalid batch" do
    assert {:cancel, "health_projection_batch_not_found"} =
             ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => 999_999_999}})

    assert {:cancel, "health_projection_invalid_job"} =
             ProjectionWorker.perform(%Oban.Job{args: %{"payload" => heart_rate()}})
  end

  @doc false
  def forward_health_query(_event, _measurements, %{repo: repo} = metadata, {pid, repo}) do
    send(pid, {:health_repo_query, metadata.query})
  end

  def forward_health_query(_event, _measurements, _metadata, _config), do: :ok

  defp perform(receipt) do
    ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => receipt["id"]}})
  end

  defp batch(batch_id, records, schema_version \\ 1) do
    %{"schema_version" => schema_version, "batch_id" => batch_id, "records" => records}
  end

  defp heart_rate do
    %{
      "kind" => "quantity",
      "uuid" => @quantity_uuid,
      "type" => "HKQuantityTypeIdentifierHeartRate",
      "value" => 72,
      "unit" => "count/min",
      "count" => 1,
      "start_at" => "2026-08-02T10:00:00+02:00",
      "end_at" => "2026-08-02T10:00:00+02:00",
      "source" => source(),
      "device" => %{
        "local_identifier" => "watch-local-id",
        "udi_device_identifier" => "01-example-watch-udi",
        "manufacturer" => "Apple Inc.",
        "model" => "Apple Watch"
      },
      "metadata" => %{"time_zone" => "Europe/Berlin"}
    }
  end

  defp unknown_quantity do
    %{
      heart_rate()
      | "uuid" => "99999999-9999-4999-8999-999999999999",
        "type" => "HKQuantityTypeIdentifierStepCount",
        "value" => 1_000,
        "unit" => "count"
    }
  end

  defp raw_sleep_sample(overrides \\ %{}) do
    Map.merge(
      %{
        "kind" => "sleep_sample",
        "uuid" => @sleep_uuid,
        "value" => "HKCategoryValueSleepAnalysisInBed",
        "start_at" => "2026-08-02T00:30:00+02:00",
        "end_at" => "2026-08-02T01:00:00+02:00",
        "source" => source(),
        "device" => %{"model" => "Apple Watch"},
        "metadata" => nil
      },
      overrides
    )
  end

  defp quantity_series_point(value, start_at, end_at) do
    %{"value" => value, "start_at" => start_at, "end_at" => end_at}
  end

  defp indexed_heart_rate(index) do
    suffix = index |> Integer.to_string(16) |> String.pad_leading(12, "0")
    Map.put(heart_rate(), "uuid", "00000000-0000-4000-8000-#{suffix}")
  end

  defp indexed_workout_activity(index) do
    suffix = index |> Integer.to_string(16) |> String.pad_leading(12, "0")

    %{
      "uuid" => "00000000-0000-4000-8000-#{suffix}",
      "activity_type" => "HKWorkoutActivityTypeRunning",
      "start_at" => "2026-08-02T08:00:00+02:00",
      "end_at" => "2026-08-02T08:00:00+02:00"
    }
  end

  defp workout do
    %{
      "kind" => "workout",
      "uuid" => @workout_uuid,
      "base_revision" => 0,
      "activity_type" => "HKWorkoutActivityTypeRunning",
      "start_at" => "2026-08-02T08:00:00+02:00",
      "end_at" => "2026-08-02T09:00:00+02:00",
      "source" => source(),
      "device" => %{"model" => "Apple Watch"},
      "metadata" => %{"time_zone" => "Europe/Berlin"},
      "statistics_source" => "all_statistics",
      "activities" => [
        %{
          "uuid" => "99999999-9999-4999-8999-999999999999",
          "activity_type" => "HKWorkoutActivityTypeRunning",
          "start_at" => "2026-08-02T08:00:00+02:00",
          "end_at" => "2026-08-02T09:00:00+02:00"
        }
      ],
      "total_energy" => %{"value" => 420.0, "unit" => "kcal"},
      "total_distance" => %{"value" => 5_000.0, "unit" => "m"}
    }
  end

  defp sleep_session do
    %{
      "kind" => "sleep_session",
      "uuid" => @sleep_uuid,
      "base_revision" => 0,
      "anchor_value" => "HKCategoryValueSleepAnalysisInBed",
      "start_at" => "2026-08-01T23:00:00+02:00",
      "end_at" => "2026-08-02T07:00:00+02:00",
      "timezone" => "Europe/Berlin",
      "source" => source(),
      "device" => %{"model" => "Apple Watch"},
      "metadata" => %{"time_zone" => "Europe/Berlin"},
      "segments" => [
        sleep_segment(
          "77777777-7777-4777-8777-777777777777",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-01T23:00:00+02:00",
          "2026-08-02T01:00:00+02:00"
        ),
        sleep_segment(
          "88888888-8888-4888-8888-888888888888",
          "HKCategoryValueSleepAnalysisAsleepREM",
          "2026-08-02T01:00:00+02:00",
          "2026-08-02T07:00:00+02:00"
        )
      ]
    }
  end

  defp sleep_segment(uuid, value, start_at, end_at) do
    %{
      "uuid" => uuid,
      "value" => value,
      "start_at" => start_at,
      "end_at" => end_at,
      "source" => source(),
      "device" => %{"model" => "Apple Watch"}
    }
  end

  defp source(bundle_id \\ "com.apple.health") do
    %{
      "bundle_id" => bundle_id,
      "version" => "26.0",
      "product_type" => "Watch9,1",
      "os_version" => "26.0"
    }
  end

  defp query!(sql, params \\ []), do: Repo.query!(sql, params).rows

  defp take_health_queries(queries \\ []) do
    receive do
      {:health_repo_query, query} -> take_health_queries([query | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
