defmodule Mcp.Health.ResolverTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.{Ingest, Resolver}
  alias Mcp.Repos.Health, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "zero remains observed, missing remains absent, and completeness is explicit" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("garmin", "cloud_pull"),
                 "steps-zero",
                 "garmin-steps-2026-08-01",
                 "garmin",
                 "activity.steps",
                 "provider_summary",
                 0,
                 "count",
                 "calendar_day",
                 "partial"
               )
             )

    assert {:ok, %{"days" => [observed, missing]}} =
             Resolver.series("activity.steps", "2026-08-01", "2026-08-02")

    assert %{
             "status" => "selected",
             "selected" => %{"value" => zero, "completeness" => "partial"}
           } = observed

    assert zero == 0.0
    assert %{"status" => "missing", "candidates" => []} = missing
  end

  test "direct and HealthKit-mirrored Garmin records remain conflicts, never a sum" do
    direct = workout_command(source("garmin", "cloud_pull"), "direct", "garmin-workout-7")

    mirrored =
      workout_command(
        source("apple_health", "device_push"),
        "mirrored",
        "healthkit-workout-9"
      )

    assert {:ok, _} = Ingest.ingest_batch(direct)
    assert {:ok, _} = Ingest.ingest_batch(mirrored)

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "conflict",
                  "conflict_reason" => "same_origin_claim",
                  "candidates" => candidates
                }
              ]
            }} =
             Resolver.series("activity.active_energy", "2026-08-01", "2026-08-01")

    assert Enum.map(candidates, & &1["value"]) == [500.0, 500.0]

    assert candidates
           |> Enum.map(&get_in(&1, ["lineage_groups", Access.at(0), "id"]))
           |> Enum.uniq()
           |> length() == 1

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "selected",
                  "selected" => %{"source" => %{"connector" => "garmin"}}
                }
              ]
            }} =
             Resolver.series("activity.active_energy", "2026-08-01", "2026-08-01", %{
               "connector" => "garmin"
             })

    assert {:ok, %{"sessions" => sessions}} =
             Resolver.sessions("2026-08-01", "2026-08-01")

    assert length(sessions) == 2
    assert sessions |> Enum.map(& &1["lineage_group"]) |> Enum.uniq() |> length() == 1
    assert Enum.all?(sessions, &(&1["lineage_status"] == "same_origin_claim"))

    assert Enum.map(sessions, &get_in(&1, ["source", "connector"])) |> Enum.sort() == [
             "apple_health",
             "garmin"
           ]
  end

  test "duplicate origin claims inside one source become an explicit lineage conflict" do
    first = workout_command(source("garmin", "cloud_pull"), "claim-1", "garmin-workout-1")
    second = workout_command(source("garmin", "cloud_pull"), "claim-2", "garmin-workout-2")

    assert {:ok, _} = Ingest.ingest_batch(first)
    assert {:ok, _} = Ingest.ingest_batch(second)

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "conflict",
                  "conflict_reason" => "same_origin_claim",
                  "candidates" => [
                    %{
                      "value" => nil,
                      "resolution_state" => "lineage_conflict",
                      "lineage_conflict_group_count" => 1,
                      "lineage_groups" => [%{"claim_count" => 2}]
                    }
                  ]
                }
              ]
            }} =
             Resolver.series("activity.active_energy", "2026-08-01", "2026-08-01")

    tombstone = %{
      "source" => source("garmin", "cloud_pull"),
      "idempotency_key" => "claim-2-delete",
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "workout",
          "external_id" => "garmin-workout-2",
          "revision" => 2,
          "operation" => "delete"
        }
      ]
    }

    assert {:ok, _} = Ingest.ingest_batch(tombstone)

    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => %{"value" => 500.0}}]}} =
             Resolver.series("activity.active_energy", "2026-08-01", "2026-08-01")
  end

  test "latest uses chronological instants and the selected input's completeness" do
    earlier =
      metric_command(
        source("withings", "cloud_pull"),
        "weight-earlier",
        "weight-1",
        "withings",
        "body.weight",
        "device_sample",
        80,
        "kg",
        "instant",
        "partial"
      )
      |> put_in(["objects", Access.at(0), "started_at"], "2026-08-01T10:00:00+02:00")
      |> put_in(["objects", Access.at(0), "ended_at"], "2026-08-01T10:00:00+02:00")

    later =
      metric_command(
        source("withings", "cloud_pull"),
        "weight-later",
        "weight-2",
        "withings",
        "body.weight",
        "device_sample",
        81,
        "kg",
        "instant",
        "complete"
      )
      |> put_in(["objects", Access.at(0), "started_at"], "2026-08-01T09:00:00Z")
      |> put_in(["objects", Access.at(0), "ended_at"], "2026-08-01T09:00:00Z")

    assert {:ok, _} = Ingest.ingest_batch(earlier)
    assert {:ok, _} = Ingest.ingest_batch(later)

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "selected",
                  "selected" => %{
                    "value" => 81.0,
                    "completeness" => "complete",
                    "input_count" => 1
                  }
                }
              ]
            }} = Resolver.series("body.weight", "2026-08-01", "2026-08-01")
  end

  test "provider assessments remain separate semantic families" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               assessment_command(
                 source("whoop", "cloud_pull"),
                 "whoop-score",
                 "whoop-cycle-1",
                 "whoop",
                 "whoop.recovery_score",
                 82
               )
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               assessment_command(
                 source("oura", "cloud_webhook"),
                 "oura-score",
                 "oura-readiness-1",
                 "oura",
                 "oura.readiness_score",
                 77
               )
             )

    assert {:ok, day} = Resolver.day("2026-08-01")

    assert %{"status" => "selected", "selected" => %{"value" => 82.0}} =
             day["assessments"]["whoop.recovery_score"]

    assert %{"status" => "selected", "selected" => %{"value" => 77.0}} =
             day["assessments"]["oura.readiness_score"]

    refute Map.has_key?(day["assessments"], "recovery_score")
    refute Map.has_key?(day["metrics"], "recovery_score")
  end

  test "SDNN and RMSSD remain separate end-to-end metrics" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("apple_health", "device_push"),
                 "apple-sdnn",
                 "apple-sdnn-1",
                 "apple",
                 "hrv.sdnn",
                 "sdnn",
                 46,
                 "ms",
                 "sleep_day",
                 "complete"
               )
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("oura", "cloud_webhook"),
                 "oura-rmssd",
                 "oura-rmssd-1",
                 "oura",
                 "hrv.rmssd",
                 "rmssd",
                 52,
                 "ms",
                 "sleep_day",
                 "complete"
               )
             )

    assert {:ok, day} = Resolver.day("2026-08-01")
    assert %{"selected" => %{"value" => 46.0}} = day["metrics"]["hrv.sdnn"]
    assert %{"selected" => %{"value" => 52.0}} = day["metrics"]["hrv.rmssd"]
  end

  test "calendar, sleep, session, and physiological-cycle time bases never collapse" do
    semantics = ~w(calendar_day sleep_day session physiological_cycle)

    Enum.with_index(semantics, 1)
    |> Enum.each(fn {time_semantics, index} ->
      assert {:ok, _} =
               Ingest.ingest_batch(
                 metric_command(
                   source("oura", "cloud_webhook"),
                   "time-base-#{time_semantics}",
                   "oura-hrv-#{time_semantics}",
                   "oura",
                   "hrv.rmssd",
                   "rmssd",
                   40 + index,
                   "ms",
                   time_semantics,
                   "complete"
                 )
               )
    end)

    assert {:ok, %{"days" => [%{"status" => "conflict", "candidates" => candidates}]}} =
             Resolver.series("hrv.rmssd", "2026-08-01", "2026-08-01")

    assert candidates |> Enum.map(& &1["time_semantics"]) |> Enum.sort() ==
             Enum.sort(semantics)

    Enum.each(semantics, fn time_semantics ->
      assert {:ok, %{"days" => [%{"status" => "selected"}]}} =
               Resolver.series("hrv.rmssd", "2026-08-01", "2026-08-01", %{
                 "time_semantics" => time_semantics
               })
    end)
  end

  test "sleep sessions retain wake-day semantics and provider stage labels" do
    command = %{
      "source" => source("oura", "cloud_webhook"),
      "idempotency_key" => "sleep-session",
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "sleep",
          "external_id" => "sleep-1",
          "revision" => 1,
          "producer" => "oura",
          "device_id" => "ring",
          "started_at" => "2026-07-31T22:30:00Z",
          "ended_at" => "2026-08-01T06:30:00Z",
          "timezone" => "Europe/Berlin",
          "local_date" => "2026-08-01",
          "time_semantics" => "sleep_day",
          "sessions" => [
            %{
              "key" => "main-sleep",
              "session_kind" => "sleep",
              "canonical_type" => "sleep",
              "provider_type" => "long_sleep",
              "started_at" => "2026-07-31T22:30:00Z",
              "ended_at" => "2026-08-01T06:30:00Z",
              "local_date" => "2026-08-01",
              "time_semantics" => "sleep_day",
              "completeness" => "complete",
              "segments" => [
                %{
                  "key" => "stage-1",
                  "segment_kind" => "sleep_stage",
                  "canonical_label" => "core",
                  "provider_label" => "light",
                  "started_at" => "2026-07-31T23:00:00Z",
                  "ended_at" => "2026-08-01T00:00:00Z"
                }
              ]
            }
          ]
        }
      ]
    }

    assert {:ok, _} = Ingest.ingest_batch(command)
    assert {:ok, %{"sessions" => []}} = Resolver.sessions("2026-07-31", "2026-07-31")

    assert {:ok, %{"sessions" => [session]}} =
             Resolver.sessions("2026-08-01", "2026-08-01")

    assert %{
             "local_date" => "2026-08-01",
             "time_semantics" => "sleep_day",
             "segments" => [%{"canonical_label" => "core", "provider_label" => "light"}],
             "source" => %{"source_ref" => source_ref, "device_ref" => device_ref}
           } = session

    assert is_binary(source_ref)
    assert is_binary(device_ref)

    for private_key <-
          ~w(source_object_id external_id connection_id device_id payload envelope_json) do
      refute Map.has_key?(session, private_key)
      refute Map.has_key?(session["source"], private_key)
    end
  end

  test "omitting an existing object from a later partial batch never deletes it" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("garmin", "cloud_pull"),
                 "first",
                 "garmin-steps",
                 "garmin",
                 "activity.steps",
                 "provider_summary",
                 12_000,
                 "count",
                 "calendar_day",
                 "complete"
               )
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("garmin", "cloud_pull"),
                 "second-partial",
                 "garmin-distance",
                 "garmin",
                 "activity.distance",
                 "provider_summary",
                 8_000,
                 "m",
                 "calendar_day",
                 "partial"
               )
             )

    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => %{"value" => 12_000.0}}]}} =
             Resolver.series("activity.steps", "2026-08-01", "2026-08-01")

    assert [[2]] = query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")
  end

  defp metric_command(
         source,
         idempotency_key,
         external_id,
         producer,
         metric_id,
         method,
         value,
         unit,
         semantics,
         completeness
       ) do
    %{
      "source" => source,
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "daily_summary",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => producer,
          "device_id" => "device",
          "local_date" => "2026-08-01",
          "time_semantics" => semantics,
          "observations" => [
            %{
              "key" => metric_id,
              "metric_id" => metric_id,
              "method" => method,
              "value" => value,
              "unit" => unit,
              "completeness" => completeness
            }
          ]
        }
      ]
    }
  end

  defp workout_command(source, idempotency_key, external_id) do
    %{
      "source" => source,
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "workout",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => "garmin",
          "device_id" => "fenix",
          "lineage_key" => "garmin-origin-workout-7",
          "started_at" => "2026-08-01T08:00:00Z",
          "ended_at" => "2026-08-01T09:00:00Z",
          "local_date" => "2026-08-01",
          "time_semantics" => "session",
          "observations" => [
            %{
              "key" => "active-energy",
              "metric_id" => "activity.active_energy",
              "method" => "workout_sum",
              "value" => 500,
              "unit" => "kcal",
              "completeness" => "complete"
            }
          ],
          "sessions" => [
            %{
              "key" => "workout",
              "session_kind" => "workout",
              "canonical_type" => "running",
              "provider_type" => "trail_running",
              "started_at" => "2026-08-01T08:00:00Z",
              "ended_at" => "2026-08-01T09:00:00Z",
              "local_date" => "2026-08-01",
              "time_semantics" => "session",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp assessment_command(source, idempotency_key, external_id, producer, id, value) do
    %{
      "source" => source,
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "daily_assessment",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => producer,
          "device_id" => "device",
          "local_date" => "2026-08-01",
          "time_semantics" => "sleep_day",
          "assessments" => [
            %{
              "key" => id,
              "assessment_id" => id,
              "state" => "available",
              "value" => value,
              "unit" => "score",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp source(connector, transport_kind) do
    %{
      "connector" => connector,
      "connection_id" => "#{connector}-test",
      "transport_kind" => transport_kind
    }
  end

  defp query!(sql) do
    %{rows: rows} = Repo.query!(sql, [])
    rows
  end
end
