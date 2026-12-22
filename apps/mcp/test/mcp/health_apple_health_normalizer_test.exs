defmodule Mcp.Health.AppleHealth.NormalizerTest do
  use ExUnit.Case, async: true

  alias Mcp.Health.AppleHealth.{Normalizer, SourceIdentity}

  @installation_id "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @quantity_uuid "11111111-1111-4111-8111-111111111111"
  @workout_uuid "22222222-2222-4222-8222-222222222222"
  @sleep_uuid "33333333-3333-4333-8333-333333333333"

  test "logical connection and installation transport identities stay separate" do
    assert "account:" <> connection_digest = connection_id = SourceIdentity.connection_id()
    assert byte_size(connection_digest) == 64
    assert SourceIdentity.valid_connection_id?(connection_id)

    assert {:ok, "installation:" <> installation_digest = installation_ref} =
             SourceIdentity.installation_ref(String.upcase(@installation_id))

    assert byte_size(installation_digest) == 64
    refute SourceIdentity.valid_connection_id?(installation_ref)
    refute String.contains?(installation_ref, "aaaaaaaa")
    assert SourceIdentity.installation_ref(@installation_id) == {:ok, installation_ref}
    assert {:error, "invalid_installation_id"} = SourceIdentity.installation_ref("iphone")
  end

  test "heart rate preserves source/device lineage without persisting raw device identifiers" do
    record =
      quantity(
        "HKQuantityTypeIdentifierHeartRate",
        72,
        "count/min",
        %{
          "source" => source("com.example.sensor"),
          "device" => %{
            "local_identifier" => "private-local-id",
            "udi_device_identifier" => "01-example-udi",
            "manufacturer" => "Example",
            "model" => "Chest Strap"
          }
        }
      )

    assert {:ok, object} = Normalizer.normalize_record(record)
    assert object["producer"] =~ ~r/\Ahealthkit\.[0-9a-f]{32}\z/
    assert object["device_id"] =~ ~r/\A[0-9a-f]{64}\z/
    assert object["device_model"] == "Chest Strap"
    assert object["time_semantics"] == "instant"
    assert object["local_date"] == "2026-08-02"
    assert object["revision"] == 1
    assert object["revision_mode"] == "immutable"
    refute Map.has_key?(object, "base_revision")

    assert [observation] = object["observations"]
    assert observation["metric_id"] == "heart_rate.sample"
    assert observation["method"] == "device_sample"
    assert observation["unit"] == "bpm"
    assert observation["completeness"] == "unknown"

    payload = Jason.encode!(object["payload"])
    refute payload =~ "private-local-id"
    refute payload =~ "01-example-udi"
    assert payload =~ object["device_id"]
    assert get_in(object, ["payload", "source", "bundle_id"]) == "com.example.sensor"
  end

  test "source product type never invents device provenance" do
    assert {:ok, object} =
             quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min")
             |> Normalizer.normalize_record()

    assert object["device_id"] == ""
    assert object["device_model"] == nil
    assert object["observations"] == []
    assert object["unmapped_count"] == 1
    assert get_in(object, ["payload", "source", "product_type"]) == "Watch9,1"
  end

  test "wire v2 preserves raw HealthKit timezone while projections use only canonical zones" do
    record =
      quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min", %{
        "start_at" => "2026-08-02T10:00:00-07:00",
        "end_at" => "2026-08-02T10:00:00-07:00",
        "device" => %{"model" => "Apple Watch"},
        "metadata" => %{"time_zone" => nil, "raw_time_zone" => "GMT-0700"}
      })

    assert {:ok, object} = Normalizer.normalize_record(record, 2)
    assert object["timezone"] == nil
    assert object["local_date"] == "2026-08-02"
    assert object["observations"] == []
    assert object["unmapped_count"] == 1
    assert get_in(object, ["payload", "metadata", "time_zone"]) == nil
    assert get_in(object, ["payload", "metadata", "raw_time_zone"]) == "GMT-0700"

    assert {:error, "invalid_metadata"} = Normalizer.normalize_record(record, 1)

    assert {:ok, utc_object} =
             record
             |> put_in(["metadata"], %{
               "time_zone" => "Etc/UTC",
               "raw_time_zone" => "UTC"
             })
             |> Map.put("start_at", "2026-08-02T17:00:00Z")
             |> Map.put("end_at", "2026-08-02T17:00:00Z")
             |> Normalizer.normalize_record(2)

    assert utc_object["timezone"] == nil
    assert get_in(utc_object, ["payload", "metadata", "time_zone"]) == "Etc/UTC"

    for schema_version <- [1, 2, 3] do
      invalid_supplied =
        record
        |> put_in(["metadata"], %{"time_zone" => "GMT-0700"})

      assert {:error, "invalid_metadata"} =
               Normalizer.normalize_record(invalid_supplied, schema_version)
    end

    assert {:ok, raw_only_v3} = Normalizer.normalize_record(record, 3)
    assert get_in(raw_only_v3, ["payload", "metadata", "raw_time_zone"]) == "GMT-0700"
    assert raw_only_v3["timezone"] == nil
  end

  test "store-local device identifiers prove device presence but never define stable identity" do
    record =
      quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min", %{
        "device" => %{"local_identifier" => "iphone-local-a", "model" => "Apple Watch"}
      })

    assert {:ok, first} = Normalizer.normalize_record(record)

    assert {:ok, second} =
             record
             |> put_in(["device", "local_identifier"], "watch-local-b")
             |> Normalizer.normalize_record()

    assert first == second
    assert first["device_id"] == ""
    assert [%{"method" => "device_sample"}] = first["observations"]
    assert get_in(first, ["payload", "device", "device_present"]) == true
    refute Jason.encode!(first) =~ "iphone-local-a"
    refute Jason.encode!(second) =~ "watch-local-b"
  end

  test "manual collection changes collection method but Apple SDNN never becomes RMSSD" do
    manual =
      quantity("HKQuantityTypeIdentifierBodyMass", 81.2, "kg", %{
        "metadata" => %{"was_user_entered" => true, "time_zone" => "Europe/Berlin"}
      })

    assert {:ok, %{"observations" => [%{"method" => "manual"}]}} =
             Normalizer.normalize_record(manual)

    whoop_mirror =
      quantity("HKQuantityTypeIdentifierHeartRateVariabilitySDNN", 43.5, "ms", %{
        "source" => source("com.whoop.ios"),
        "metadata" => %{"was_user_entered" => true, "time_zone" => "Europe/Berlin"}
      })

    assert {:ok, object} = Normalizer.normalize_record(whoop_mirror)

    assert [
             %{
               "metric_id" => "hrv.sdnn",
               "method" => "sdnn",
               "unit" => "ms",
               "value" => 43.5
             }
           ] = object["observations"]

    refute Jason.encode!(object) =~ "rmssd"
  end

  test "the mapping boundary retains unknown types as source evidence and rejects known wrong units" do
    unknown = quantity("HKQuantityTypeIdentifierStepCount", 1_234, "count")

    assert {:ok,
            %{
              "observations" => [],
              "unmapped_count" => 1,
              "payload" => %{"type" => "HKQuantityTypeIdentifierStepCount"}
            }} = Normalizer.normalize_record(unknown)

    assert {:error, "invalid_quantity_unit"} =
             quantity("HKQuantityTypeIdentifierHeartRateVariabilitySDNN", 42, "s")
             |> Normalizer.normalize_record()

    assert {:error, "invalid_record_kind"} =
             Normalizer.normalize_record(%{"kind" => "electrocardiogram"})

    assert {:error, "unknown_field"} =
             unknown |> Map.put("future_field", 1) |> Normalizer.normalize_record()
  end

  test "wire v1 stays compatible and closed while wire v2 retains an exact quantity series" do
    v1 = quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min")

    assert {:ok, v1_object} = Normalizer.normalize_record(v1)
    assert {:ok, ^v1_object} = Normalizer.normalize_record(v1, 1)

    series = [
      quantity_series_point(
        70,
        "2026-08-02T10:00:00+02:00",
        "2026-08-02T10:01:00+02:00"
      ),
      quantity_series_point(
        72,
        "2026-08-02T10:01:00+02:00",
        "2026-08-02T10:02:00+02:00"
      ),
      quantity_series_point(
        74,
        "2026-08-02T10:02:00+02:00",
        "2026-08-02T10:03:00+02:00"
      )
    ]

    condensed =
      v1
      |> Map.put("value", 72)
      |> Map.put("count", 3)
      |> Map.put("end_at", "2026-08-02T10:03:00+02:00")
      |> Map.put("series", series)

    assert {:error, "unknown_field"} = Normalizer.normalize_record(condensed)
    assert {:error, "unknown_field"} = Normalizer.normalize_record(condensed, 1)

    assert {:ok, object} = Normalizer.normalize_record(condensed, 2)
    assert object["observations"] == []
    assert object["unmapped_count"] == 1

    assert get_in(object, ["payload", "series"]) == [
             %{
               "value" => 70,
               "start_at" => "2026-08-02T08:00:00Z",
               "end_at" => "2026-08-02T08:01:00Z"
             },
             %{
               "value" => 72,
               "start_at" => "2026-08-02T08:01:00Z",
               "end_at" => "2026-08-02T08:02:00Z"
             },
             %{
               "value" => 74,
               "start_at" => "2026-08-02T08:02:00Z",
               "end_at" => "2026-08-02T08:03:00Z"
             }
           ]

    assert {:ok, count_one_without_series} = Normalizer.normalize_record(v1, 2)
    assert count_one_without_series == v1_object
    assert get_in(count_one_without_series, ["payload", "series"]) == nil

    assert {:ok, count_one_with_null} =
             v1 |> Map.put("series", nil) |> Normalizer.normalize_record(2)

    assert count_one_with_null == v1_object
    assert get_in(count_one_with_null, ["payload", "series"]) == nil
  end

  test "wire v2 quantity series fails closed on absence, count drift, containment, order, and fields" do
    parent =
      quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min", %{
        "count" => 2,
        "end_at" => "2026-08-02T10:02:00+02:00"
      })

    first =
      quantity_series_point(
        70,
        "2026-08-02T10:00:00+02:00",
        "2026-08-02T10:01:00+02:00"
      )

    second =
      quantity_series_point(
        74,
        "2026-08-02T10:01:00+02:00",
        "2026-08-02T10:02:00+02:00"
      )

    assert {:error, "missing_quantity_series"} = Normalizer.normalize_record(parent, 2)

    assert {:error, "invalid_quantity_series"} =
             parent |> Map.put("series", [first]) |> Normalizer.normalize_record(2)

    assert {:error, "invalid_quantity_series"} =
             parent
             |> Map.put("count", 1)
             |> Map.put("series", [first])
             |> Normalizer.normalize_record(2)

    outside =
      quantity_series_point(
        74,
        "2026-08-02T10:01:00+02:00",
        "2026-08-02T10:03:00+02:00"
      )

    assert {:error, "invalid_quantity_series"} =
             parent |> Map.put("series", [first, outside]) |> Normalizer.normalize_record(2)

    assert {:error, "invalid_quantity_series"} =
             parent |> Map.put("series", [second, first]) |> Normalizer.normalize_record(2)

    assert {:error, "invalid_quantity_series"} =
             parent
             |> Map.put("series", [first, Map.put(second, "future_field", "private")])
             |> Normalizer.normalize_record(2)

    assert {:error, "unknown_field"} =
             parent
             |> Map.put("series", [first, second])
             |> Map.put("future_field", "private")
             |> Normalizer.normalize_record(2)
  end

  test "wire v2 quantity series accepts 5,000 points and rejects 5,001" do
    point =
      quantity_series_point(
        72,
        "2026-08-02T10:00:00+02:00",
        "2026-08-02T10:00:00+02:00"
      )

    maximum_series = List.duplicate(point, 5_000)

    maximum =
      quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min", %{
        "count" => 5_000,
        "series" => maximum_series
      })

    assert {:ok, object} = Normalizer.normalize_record(maximum, 2)
    assert length(get_in(object, ["payload", "series"])) == 5_000

    assert {:error, "invalid_quantity_series"} =
             maximum
             |> Map.put("count", 5_001)
             |> Map.put("series", [point | maximum_series])
             |> Normalizer.normalize_record(2)
  end

  test "a batch rejects duplicate logical objects before persistence" do
    record = quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min")

    assert {:error, "duplicate_record_identity"} =
             Normalizer.normalize_records([record, record])

    deletion = %{
      "kind" => "deleted",
      "uuid" => @quantity_uuid,
      "object_kind" => "quantity"
    }

    assert {:error, "duplicate_record_identity"} =
             Normalizer.normalize_records([record, deletion])
  end

  test "condensed quantity samples remain evidence instead of becoming unweighted observations" do
    condensed =
      quantity("HKQuantityTypeIdentifierHeartRate", 88, "count/min", %{
        "count" => 120,
        "device" => %{"model" => "Apple Watch"}
      })

    assert {:ok,
            %{
              "observations" => [],
              "unmapped_count" => 1,
              "payload" => %{"count" => 120, "value" => 88}
            }} = Normalizer.normalize_record(condensed)

    assert {:error, "invalid_quantity_count"} =
             condensed |> Map.put("count", 0) |> Normalizer.normalize_record()

    assert {:error, "invalid_quantity_count"} =
             condensed
             |> Map.put("count", 2_147_483_648)
             |> Normalizer.normalize_record()

    assert {:error, "invalid_number"} =
             condensed |> Map.put("value", 1.0e308) |> Normalizer.normalize_record()
  end

  test "external source identifiers are bounded strings, pseudonymized, and exact lineage" do
    first =
      quantity("HKQuantityTypeIdentifierHeartRate", 60, "count/min", %{
        "metadata" => %{
          "external_uuid" => "server-row:not-a-uuid",
          "time_zone" => "Europe/Berlin"
        }
      })

    second = Map.put(first, "uuid", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")

    assert {:ok, first_object} = Normalizer.normalize_record(first)
    assert {:ok, second_object} = Normalizer.normalize_record(second)
    assert first_object["lineage_key"] == second_object["lineage_key"]

    metadata = get_in(first_object, ["payload", "metadata"])
    assert metadata["external_uuid_hash"] =~ ~r/\A[0-9a-f]{64}\z/
    refute Map.has_key?(metadata, "external_uuid")
    refute Jason.encode!(first_object) =~ "server-row:not-a-uuid"
  end

  test "missing capture timezone never creates a mapped daily fact and UTC evidence date is stable" do
    first =
      quantity("HKQuantityTypeIdentifierHeartRate", 72, "count/min", %{
        "start_at" => "2026-08-02T00:30:00+02:00",
        "end_at" => "2026-08-02T00:30:00+02:00",
        "device" => %{"model" => "Apple Watch"},
        "metadata" => %{}
      })

    second =
      first
      |> Map.put("start_at", "2026-08-01T22:30:00Z")
      |> Map.put("end_at", "2026-08-01T22:30:00Z")

    assert {:ok, first_object} = Normalizer.normalize_record(first)
    assert {:ok, second_object} = Normalizer.normalize_record(second)
    assert first_object == second_object
    assert first_object["local_date"] == "2026-08-01"
    assert first_object["observations"] == []
    assert first_object["unmapped_count"] == 1

    zoned_first = put_in(first, ["metadata"], %{"time_zone" => "Europe/Berlin"})
    zoned_second = put_in(second, ["metadata"], %{"time_zone" => "Europe/Berlin"})

    assert {:ok, first_zoned_object} = Normalizer.normalize_record(zoned_first)
    assert {:ok, second_zoned_object} = Normalizer.normalize_record(zoned_second)
    assert first_zoned_object == second_zoned_object
    assert first_zoned_object["local_date"] == "2026-08-02"
    assert [%{"method" => "device_sample"}] = first_zoned_object["observations"]
  end

  test "sync lineage requires an exact identifier/version pair" do
    sync_identifier = "private-account-row-314159"

    with_sync =
      quantity("HKQuantityTypeIdentifierHeartRate", 60, "count/min", %{
        "metadata" => %{"sync_identifier" => sync_identifier, "sync_version" => 4}
      })

    assert {:ok, object} = Normalizer.normalize_record(with_sync)
    assert object["provider_revision"] == "4"
    assert is_binary(object["lineage_key"])

    assert get_in(object, ["payload", "metadata", "sync_identifier_hash"]) =~
             ~r/\A[0-9a-f]{64}\z/

    refute Map.has_key?(get_in(object, ["payload", "metadata"]), "sync_identifier")
    refute Jason.encode!(object) =~ sync_identifier

    assert {:ok, same_lineage} =
             with_sync
             |> Map.put("uuid", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
             |> Normalizer.normalize_record()

    assert same_lineage["lineage_key"] == object["lineage_key"]

    assert {:ok, different_lineage} =
             with_sync
             |> put_in(["metadata", "sync_identifier"], "different-source-object")
             |> Normalizer.normalize_record()

    refute different_lineage["lineage_key"] == object["lineage_key"]

    missing_version =
      put_in(with_sync, ["metadata"], %{"sync_identifier" => sync_identifier})

    assert {:error, "invalid_metadata"} = Normalizer.normalize_record(missing_version)

    assert {:error, "invalid_metadata"} =
             with_sync
             |> put_in(["metadata", "sync_version"], 2_147_483_648)
             |> Normalizer.normalize_record()
  end

  test "workouts map controlled totals and retain unknown activity types as other" do
    assert {:ok, workout} = Normalizer.normalize_record(workout())
    assert workout["producer"] == "apple"
    assert workout["unmapped_count"] == 0

    assert [session] = workout["sessions"]
    assert session["canonical_type"] == "running"
    assert session["time_semantics"] == "session"
    assert session["completeness"] == "unknown"

    assert workout["observations"]
           |> Enum.map(&{&1["metric_id"], &1["method"], &1["value"]})
           |> Enum.sort() ==
             [
               {"activity.active_energy", "workout_sum", 420.0},
               {"activity.distance", "workout_sum", 5_000.0}
             ]

    assert {:ok, unknown} =
             workout()
             |> Map.put("activity_type", "HKWorkoutActivityTypeFutureSport")
             |> Normalizer.normalize_record()

    assert get_in(unknown, ["sessions", Access.at(0), "canonical_type"]) == "other"
    assert unknown["unmapped_count"] == 1

    assert {:error, "invalid_workout_total"} =
             workout()
             |> put_in(["total_energy", "unit"], "kJ")
             |> Normalizer.normalize_record()
  end

  test "workouts use server content revisions, modern statistics, and safe activity partitions" do
    assert {:ok, workout_object} =
             workout()
             |> put_in(["total_energy", "value"], 430.0)
             |> Normalizer.normalize_record()

    assert workout_object["revision"] == 1
    assert workout_object["revision_mode"] == "content"
    assert workout_object["base_revision"] == 0
    assert get_in(workout_object, ["payload", "statistics_source"]) == "all_statistics"

    assert {:ok, quantity_type_statistics} =
             workout()
             |> Map.put("statistics_source", "statistics_for_quantity_type")
             |> Normalizer.normalize_record()

    assert get_in(quantity_type_statistics, ["payload", "statistics_source"]) ==
             "statistics_for_quantity_type"

    assert {:ok, not_collected} =
             workout()
             |> Map.put("statistics_source", "not_collected")
             |> Map.put("total_energy", nil)
             |> Map.put("total_distance", nil)
             |> Normalizer.normalize_record(2)

    assert get_in(not_collected, ["payload", "statistics_source"]) == "not_collected"
    assert get_in(not_collected, ["payload", "total_energy"]) == nil
    assert get_in(not_collected, ["payload", "total_distance"]) == nil
    assert not_collected["observations"] == []

    assert {:error, "invalid_workout_statistics_source"} =
             workout()
             |> Map.put("statistics_source", "not_collected")
             |> Map.put("total_energy", nil)
             |> Map.put("total_distance", nil)
             |> Normalizer.normalize_record(1)

    assert {:ok, _not_collected_v3} =
             workout()
             |> Map.put("statistics_source", "not_collected")
             |> Map.put("total_energy", nil)
             |> Map.put("total_distance", nil)
             |> Normalizer.normalize_record(3)

    assert {:error, "invalid_workout_statistics_source"} =
             workout()
             |> Map.put("statistics_source", "not_collected")
             |> Normalizer.normalize_record()

    assert {:error, "invalid_workout_statistics_source"} =
             workout()
             |> Map.put("statistics_source", "statistics_for_type")
             |> Normalizer.normalize_record()

    assert {:error, "invalid_base_revision"} =
             workout()
             |> Map.put("base_revision", -1)
             |> Normalizer.normalize_record()

    utc_workout =
      workout()
      |> Map.put("start_at", "2026-08-02T06:00:00Z")
      |> Map.put("end_at", "2026-08-02T07:00:00Z")
      |> put_in(["activities", Access.at(0), "start_at"], "2026-08-02T06:00:00Z")
      |> put_in(["activities", Access.at(0), "end_at"], "2026-08-02T07:00:00Z")

    assert Normalizer.normalize_record(workout()) == Normalizer.normalize_record(utc_workout)

    assert {:error, "invalid_workout_statistics_source"} =
             workout()
             |> Map.put("statistics_source", "deprecated_total_property")
             |> Normalizer.normalize_record()

    assert {:error, "invalid_workout_total"} =
             workout()
             |> put_in(["total_energy", "value"], 1.0e308)
             |> Normalizer.normalize_record()

    interval_activities = [
      workout_activity(
        "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "HKWorkoutActivityTypeRunning",
        "2026-08-02T08:00:00+02:00",
        "2026-08-02T08:20:00+02:00"
      ),
      workout_activity(
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
        "HKWorkoutActivityTypeRunning",
        "2026-08-02T08:25:00+02:00",
        "2026-08-02T09:00:00+02:00"
      )
    ]

    assert {:ok, interval_workout} =
             workout()
             |> Map.put("activities", interval_activities)
             |> Normalizer.normalize_record()

    assert get_in(interval_workout, ["sessions", Access.at(0), "canonical_type"]) == "running"

    heterogeneous =
      put_in(
        interval_activities,
        [Access.at(1), "activity_type"],
        "HKWorkoutActivityTypeCycling"
      )

    assert {:ok, multisport} =
             workout()
             |> Map.put("activities", heterogeneous)
             |> Normalizer.normalize_record()

    assert get_in(multisport, ["sessions", Access.at(0), "canonical_type"]) == "other"
    assert multisport["unmapped_count"] == 1

    assert {:error, "invalid_workout_activities"} =
             workout()
             |> Map.put(
               "activities",
               put_in(
                 interval_activities,
                 [Access.at(1), "start_at"],
                 "2026-08-02T08:15:00+02:00"
               )
             )
             |> Normalizer.normalize_record()

    assert {:error, "invalid_workout_activities"} =
             workout()
             |> Map.put(
               "activities",
               put_in(
                 interval_activities,
                 [Access.at(0), "start_at"],
                 "2026-08-02T07:59:00+02:00"
               )
             )
             |> Normalizer.normalize_record()
  end

  test "workouts accept 3,000 activities and reject 3,001" do
    activities = Enum.map(1..3_000, &indexed_workout_activity/1)

    assert {:ok, object} =
             workout()
             |> Map.put("activities", activities)
             |> Normalizer.normalize_record()

    assert length(get_in(object, ["payload", "activities"])) == 3_000

    assert {:error, "invalid_workout_activities"} =
             workout()
             |> Map.put("activities", activities ++ [indexed_workout_activity(3_001)])
             |> Normalizer.normalize_record()
  end

  test "wire v2 raw sleep samples allow nullable timezone and heterogeneous lineage" do
    apple =
      sleep_sample(%{
        "metadata" => %{"time_zone" => nil},
        "device" => %{"model" => "Apple Watch"}
      })

    other =
      sleep_sample(%{
        "uuid" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "value" => "HKCategoryValueSleepAnalysisAsleepCore",
        "source" => source("com.example.sleep"),
        "device" => %{"manufacturer" => "Example", "model" => "Sleep Sensor"},
        "metadata" => nil
      })

    assert {:error, "invalid_record_kind"} = Normalizer.normalize_record(apple, 1)
    assert {:ok, [apple_object, other_object]} = Normalizer.normalize_records([apple, other], 2)

    assert apple_object["resource_kind"] == "apple_health.sleep_sample"
    assert apple_object["revision_mode"] == "immutable"
    assert apple_object["timezone"] == nil
    assert apple_object["local_date"] == "2026-08-01"

    assert get_in(apple_object, ["payload", "value"]) ==
             "HKCategoryValueSleepAnalysisInBed"

    refute Map.has_key?(apple_object["payload"], "canonical_label")

    assert other_object["producer"] =~ ~r/\Ahealthkit\.[0-9a-f]{32}\z/
    assert other_object["device_model"] == "Sleep Sensor"
    assert other_object["timezone"] == nil

    assert get_in(other_object, ["payload", "value"]) ==
             "HKCategoryValueSleepAnalysisAsleepCore"

    refute Map.has_key?(other_object["payload"], "canonical_label")

    tombstone = %{
      "kind" => "deleted",
      "uuid" => apple["uuid"],
      "object_kind" => "sleep_sample"
    }

    assert {:error, "invalid_tombstone"} = Normalizer.normalize_record(tombstone, 1)

    assert {:ok,
            %{
              "resource_kind" => "apple_health.sleep_sample",
              "external_id" => @sleep_uuid,
              "operation" => "delete"
            }} = Normalizer.normalize_record(tombstone, 2)

    assert {:error, "unknown_field"} =
             apple |> Map.put("future_field", "private") |> Normalizer.normalize_record(2)
  end

  test "ambiguous Apple workout labels never invent intensity or modality" do
    for activity_type <- [
          "HKWorkoutActivityTypeCrossTraining",
          "HKWorkoutActivityTypeMixedCardio",
          "HKWorkoutActivityTypePilates",
          "HKWorkoutActivityTypeMindAndBody",
          "HKWorkoutActivityTypeCooldown"
        ] do
      record =
        workout()
        |> Map.put("activity_type", activity_type)
        |> put_in(["activities", Access.at(0), "activity_type"], activity_type)

      assert {:ok, object} = Normalizer.normalize_record(record)
      assert get_in(object, ["sessions", Access.at(0), "canonical_type"]) == "other"
      assert object["unmapped_count"] == 1
    end
  end

  test "sleep uses wake-day semantics and elapsed instants across spring DST" do
    record = %{
      "kind" => "sleep_session",
      "uuid" => @sleep_uuid,
      "base_revision" => 0,
      "anchor_value" => "HKCategoryValueSleepAnalysisInBed",
      "start_at" => "2026-03-29T01:30:00+01:00",
      "end_at" => "2026-03-29T04:30:00+02:00",
      "timezone" => "Europe/Berlin",
      "source" => source(),
      "device" => nil,
      "metadata" => %{"time_zone" => "Europe/Berlin"},
      "segments" => [
        segment(
          "44444444-4444-4444-8444-444444444444",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-03-29T01:30:00+01:00",
          "2026-03-29T03:00:00+02:00"
        ),
        segment(
          "55555555-5555-4555-8555-555555555555",
          "HKCategoryValueSleepAnalysisAsleepDeep",
          "2026-03-29T03:00:00+02:00",
          "2026-03-29T04:00:00+02:00"
        ),
        segment(
          "66666666-6666-4666-8666-666666666666",
          "HKCategoryValueSleepAnalysisAwake",
          "2026-03-29T04:00:00+02:00",
          "2026-03-29T04:30:00+02:00"
        )
      ]
    }

    assert {:ok, object} = Normalizer.normalize_record(record, 1)
    assert object["local_date"] == "2026-03-29"
    assert object["time_semantics"] == "sleep_day"
    assert object["base_revision"] == 0
    assert object["revision_mode"] == "content"

    assert [session] = object["sessions"]
    assert session["local_date"] == "2026-03-29"
    assert Enum.map(session["segments"], & &1["canonical_label"]) == ["core", "deep", "awake"]
    refute Enum.any?(session["segments"], &(&1["canonical_label"] == "in_bed"))

    assert Enum.map(get_in(object, ["payload", "segments"]), & &1["canonical_label"]) ==
             ["core", "deep", "awake"]

    assert object["mapping_version"] == 1

    assert {:ok, v2_object} = Normalizer.normalize_record(record, 2)
    assert v2_object["mapping_version"] == 2

    assert Enum.all?(get_in(v2_object, ["payload", "segments"]), fn segment ->
             not Map.has_key?(segment, "canonical_label")
           end)

    by_metric = Map.new(object["observations"], &{&1["metric_id"], &1["value"]})
    assert_in_delta by_metric["sleep.in_bed_duration"], 120.0, 0.0001
    assert_in_delta by_metric["sleep.duration"], 90.0, 0.0001
    assert_in_delta by_metric["sleep.efficiency"], 0.75, 0.0001
  end

  test "sleep elapsed time stays correct across the repeated hour in fall DST" do
    record =
      sleep_session()
      |> Map.merge(%{
        "start_at" => "2026-10-25T01:30:00+02:00",
        "end_at" => "2026-10-25T03:30:00+01:00",
        "segments" => [
          segment(
            "44444444-4444-4444-8444-444444444444",
            "HKCategoryValueSleepAnalysisAsleepCore",
            "2026-10-25T01:30:00+02:00",
            "2026-10-25T02:30:00+02:00"
          ),
          segment(
            "55555555-5555-4555-8555-555555555555",
            "HKCategoryValueSleepAnalysisAsleepDeep",
            "2026-10-25T02:30:00+02:00",
            "2026-10-25T02:30:00+01:00"
          ),
          segment(
            "66666666-6666-4666-8666-666666666666",
            "HKCategoryValueSleepAnalysisAwake",
            "2026-10-25T02:30:00+01:00",
            "2026-10-25T03:30:00+01:00"
          )
        ]
      })

    assert {:ok, object} = Normalizer.normalize_record(record)
    assert object["local_date"] == "2026-10-25"

    by_metric = Map.new(object["observations"], &{&1["metric_id"], &1["value"]})
    assert_in_delta by_metric["sleep.in_bed_duration"], 180.0, 0.0001
    assert_in_delta by_metric["sleep.duration"], 120.0, 0.0001
    assert_in_delta by_metric["sleep.efficiency"], 2 / 3, 0.0001
  end

  test "sleep fails closed on timezone drift, overlap, and in-bed pseudo-segments" do
    base = sleep_session()

    assert {:error, "invalid_sleep_anchor"} =
             base
             |> Map.put("anchor_value", "HKCategoryValueSleepAnalysisAsleepCore")
             |> Normalizer.normalize_record()

    utc_equivalent =
      base
      |> Map.put("start_at", "2026-08-01T21:00:00Z")
      |> Map.put("end_at", "2026-08-02T05:00:00Z")
      |> update_in(["segments"], fn [first, second] ->
        [
          %{first | "start_at" => "2026-08-01T21:00:00Z", "end_at" => "2026-08-01T23:00:00Z"},
          %{second | "start_at" => "2026-08-01T23:00:00Z", "end_at" => "2026-08-02T05:00:00Z"}
        ]
      end)

    assert Normalizer.normalize_record(base) == Normalizer.normalize_record(utc_equivalent)

    overlapping =
      update_in(base, ["segments"], fn [first, second] ->
        [first, %{second | "start_at" => "2026-08-01T23:30:00+02:00"}]
      end)

    assert {:error, "invalid_sleep_session"} = Normalizer.normalize_record(overlapping)

    assert {:error, "invalid_sleep_segment"} =
             base
             |> put_in(
               ["segments", Access.at(0), "value"],
               "HKCategoryValueSleepAnalysisInBed"
             )
             |> Normalizer.normalize_record()

    mixed_lineage =
      put_in(
        base,
        ["segments", Access.at(0), "source"],
        source("com.example.sleep")
      )

    assert {:error, "mixed_sleep_lineage"} = Normalizer.normalize_record(mixed_lineage)

    mixed_device =
      put_in(
        base,
        ["segments", Access.at(0), "device"],
        %{"local_identifier" => "other-device", "model" => "Different Watch"}
      )

    assert {:error, "mixed_sleep_lineage"} = Normalizer.normalize_record(mixed_device)
  end

  test "sleep gaps remain missing and do not become zero sleep or exact efficiency" do
    gapped =
      sleep_session()
      |> put_in(["segments", Access.at(0), "start_at"], "2026-08-01T23:30:00+02:00")

    assert {:ok, object} = Normalizer.normalize_record(gapped)

    assert Enum.map(object["observations"], & &1["metric_id"]) == [
             "sleep.in_bed_duration"
           ]

    assert get_in(object, ["sessions", Access.at(0), "completeness"]) == "partial"

    future_stage =
      sleep_session()
      |> put_in(
        ["segments", Access.at(0), "value"],
        "HKCategoryValueSleepAnalysisAsleepFutureStage"
      )

    assert {:ok, future_object} = Normalizer.normalize_record(future_stage)
    assert future_object["unmapped_count"] == 1

    assert Enum.map(future_object["observations"], & &1["metric_id"]) == [
             "sleep.in_bed_duration"
           ]

    assert get_in(future_object, ["sessions", Access.at(0), "segments", Access.at(0)])
           |> Map.take(["canonical_label", "provider_label"]) == %{
             "canonical_label" => "unmapped",
             "provider_label" => "HKCategoryValueSleepAnalysisAsleepFutureStage"
           }
  end

  test "deletions declare server content revisioning and never infer stage deletion" do
    assert {:ok,
            %{
              "resource_kind" => "apple_health.quantity_sample",
              "external_id" => @quantity_uuid,
              "revision" => 1,
              "revision_mode" => "content",
              "operation" => "delete"
            }} =
             Normalizer.normalize_record(%{
               "kind" => "deleted",
               "uuid" => @quantity_uuid,
               "object_kind" => "quantity"
             })

    assert {:error, "invalid_tombstone"} =
             Normalizer.normalize_record(%{
               "kind" => "deleted",
               "uuid" => @quantity_uuid,
               "object_kind" => "unknown"
             })

    assert {:error, "invalid_tombstone"} =
             Normalizer.normalize_record(%{
               "kind" => "deleted",
               "uuid" => "77777777-7777-4777-8777-777777777777",
               "object_kind" => "sleep_stage"
             })
  end

  test "batch normalization is bounded and fails the entire batch on one invalid record" do
    records =
      Enum.map(1..Normalizer.max_records(), fn index ->
        uuid =
          index
          |> Integer.to_string(16)
          |> String.pad_leading(12, "0")
          |> then(&"00000000-0000-4000-8000-#{&1}")

        quantity("HKQuantityTypeIdentifierHeartRate", 60, "count/min", %{"uuid" => uuid})
      end)

    assert {:ok, normalized} = Normalizer.normalize_records(records)
    assert length(normalized) == Normalizer.max_records()

    assert {:error, "invalid_record_count"} =
             Normalizer.normalize_records(records ++ [List.first(records)])

    invalid =
      quantity("HKQuantityTypeIdentifierHeartRate", 60, "Hz", %{
        "uuid" => "ffffffff-ffff-4fff-8fff-ffffffffffff"
      })

    assert {:error, "invalid_quantity_unit"} =
             Normalizer.normalize_records([List.first(records), invalid])
  end

  defp quantity(type, value, unit, overrides \\ %{}) do
    Map.merge(
      %{
        "kind" => "quantity",
        "uuid" => @quantity_uuid,
        "type" => type,
        "value" => value,
        "unit" => unit,
        "count" => 1,
        "start_at" => "2026-08-02T10:00:00+02:00",
        "end_at" => "2026-08-02T10:00:00+02:00",
        "source" => source(),
        "device" => nil,
        "metadata" => %{"time_zone" => "Europe/Berlin"}
      },
      overrides
    )
  end

  defp quantity_series_point(value, start_at, end_at) do
    %{"value" => value, "start_at" => start_at, "end_at" => end_at}
  end

  defp sleep_sample(overrides) do
    Map.merge(
      %{
        "kind" => "sleep_sample",
        "uuid" => @sleep_uuid,
        "value" => "HKCategoryValueSleepAnalysisInBed",
        "start_at" => "2026-08-02T00:30:00+02:00",
        "end_at" => "2026-08-02T01:00:00+02:00",
        "source" => source(),
        "device" => nil,
        "metadata" => nil
      },
      overrides
    )
  end

  defp source(bundle_id \\ "com.apple.health") do
    %{
      "bundle_id" => bundle_id,
      "version" => "26.0",
      "product_type" => "Watch9,1",
      "os_version" => "26.0"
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
      "device" => nil,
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

  defp workout_activity(uuid, activity_type, start_at, end_at) do
    %{
      "uuid" => uuid,
      "activity_type" => activity_type,
      "start_at" => start_at,
      "end_at" => end_at
    }
  end

  defp indexed_workout_activity(index) do
    suffix = index |> Integer.to_string(16) |> String.pad_leading(12, "0")

    workout_activity(
      "00000000-0000-4000-8000-#{suffix}",
      "HKWorkoutActivityTypeRunning",
      "2026-08-02T08:00:00+02:00",
      "2026-08-02T08:00:00+02:00"
    )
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
      "device" => nil,
      "metadata" => %{"time_zone" => "Europe/Berlin"},
      "segments" => [
        segment(
          "77777777-7777-4777-8777-777777777777",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-01T23:00:00+02:00",
          "2026-08-02T01:00:00+02:00"
        ),
        segment(
          "88888888-8888-4888-8888-888888888888",
          "HKCategoryValueSleepAnalysisAsleepREM",
          "2026-08-02T01:00:00+02:00",
          "2026-08-02T07:00:00+02:00"
        )
      ]
    }
  end

  defp segment(uuid, value, start_at, end_at) do
    %{
      "uuid" => uuid,
      "value" => value,
      "start_at" => start_at,
      "end_at" => end_at,
      "source" => source(),
      "device" => nil
    }
  end
end
