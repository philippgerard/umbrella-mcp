defmodule Mcp.Health.IngestTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.{Ingest, Resolver}
  alias Mcp.Repos.Health, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "accepted evidence stays invisible until projection succeeds" do
    assert {:ok, %{"status" => "accepted", "operation" => "accepted"} = receipt} =
             Ingest.accept_batch(command("batch-1", 1, 42.5))

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert {:ok,
            %{
              "id" => id,
              "status" => "projected",
              "operation" => "projected",
              "object_count" => 1,
              "projected_count" => 1
            }} = Ingest.project_batch(receipt["id"])

    assert id == receipt["id"]

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "selected",
                  "selected" => %{
                    "value" => 42.5,
                    "unit" => "ms",
                    "method" => "sdnn",
                    "source" => %{
                      "connector" => "apple_health",
                      "transport_kinds" => ["device_push"],
                      "producer" => "apple",
                      "source_ref" => source_ref,
                      "device_ref" => device_ref
                    }
                  }
                }
              ]
            }} = Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert is_binary(source_ref)
    assert is_binary(device_ref)
  end

  test "batch and revision identities fail closed while canonical hashes ignore map order" do
    original = command("batch-idempotent", 1, 40.0)
    reordered = original |> Map.to_list() |> Enum.reverse() |> Map.new()

    assert {:ok, first} = Ingest.accept_batch(original)
    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} = Ingest.accept_batch(reordered)
    assert same_id == first["id"]

    changed =
      put_in(original, ["objects", Access.at(0), "observations", Access.at(0), "value"], 41.0)

    assert {:error, "idempotency_conflict"} = Ingest.accept_batch(changed)

    revision_conflict = Map.put(changed, "idempotency_key", "batch-other-key")
    assert {:error, "mapping_nondeterminism"} = Ingest.accept_batch(revision_conflict)

    source_conflict =
      original
      |> Map.put("idempotency_key", "batch-source-conflict")
      |> put_in(
        ["objects", Access.at(0), "payload", "sample_uuid"],
        "different-source-evidence"
      )

    assert {:error, "source_revision_conflict"} = Ingest.accept_batch(source_conflict)

    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "a failed correction preserves the last projected revision" do
    assert {:ok, %{"status" => "projected"}} = Ingest.ingest_batch(command("initial", 1, 40.0))

    invalid =
      command("bad-correction", 2, 99.0)
      |> put_in(["objects", Access.at(0), "observations", Access.at(0), "method"], "rmssd")

    assert {:ok, %{"status" => "accepted"} = accepted} = Ingest.accept_batch(invalid)

    assert {:error,
            %{
              "code" => "invalid_method",
              "receipt" => %{"status" => "failed", "failure_phase" => "validation"}
            }} = Ingest.project_batch(accepted["id"])

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 40.0}, "status" => "selected"}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert [[1, "projected", 1], [2, "accepted", 0]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects ORDER BY revision"
             )
  end

  test "higher revisions reproject atomically, stale replays cannot roll data back" do
    assert {:ok, _} = Ingest.ingest_batch(command("revision-1", 1, 40.0))
    assert {:ok, _} = Ingest.ingest_batch(command("revision-2", 2, 55.0))

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 55.0}, "status" => "selected"}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    stale = command("stale-replay", 1, 40.0)
    assert {:ok, accepted} = Ingest.accept_batch(stale)

    assert {:error, %{"code" => "stale_revision"}} = Ingest.project_batch(accepted["id"])

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 55.0}, "status" => "selected"}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert [[1, "superseded", 0], [2, "projected", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects ORDER BY revision"
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_daily_projections")
  end

  test "a higher mapping version can safely reproject the same source revision" do
    assert {:ok, _} = Ingest.ingest_batch(command("mapping-v1", 1, 40.0))

    mapping_v2 =
      command("mapping-v2", 1, 55.0)
      |> put_in(["objects", Access.at(0), "mapping_version"], 2)

    assert {:ok, %{"status" => "projected"}} = Ingest.ingest_batch(mapping_v2)

    assert {:ok, %{"days" => [%{"selected" => %{"value" => 55.0}}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert [[1, 1, "superseded", 0], [1, 2, "projected", 1]] =
             query!(
               "SELECT revision, mapping_version, projection_state, is_current FROM health_source_objects ORDER BY mapping_version"
             )

    nondeterministic =
      mapping_v2
      |> Map.put("idempotency_key", "mapping-v2-different")
      |> put_in(["objects", Access.at(0), "observations", Access.at(0), "value"], 56.0)

    assert {:error, "mapping_nondeterminism"} = Ingest.accept_batch(nondeterministic)
  end

  test "a stale object rolls back every activation in a multi-object batch" do
    object_a_v1 = command("a-v1", 1, 40.0)

    object_b_v1 =
      command("b-v1", 1, 50.0)
      |> put_in(["objects", Access.at(0), "external_id"], "apple-hrv-2")

    object_b_v2 =
      command("b-v2", 2, 60.0)
      |> put_in(["objects", Access.at(0), "external_id"], "apple-hrv-2")

    assert {:ok, _} = Ingest.ingest_batch(object_a_v1)
    assert {:ok, _} = Ingest.ingest_batch(object_b_v1)
    assert {:ok, _} = Ingest.ingest_batch(object_b_v2)

    object_a_v2 = command("unused", 2, 70.0)["objects"] |> hd()
    stale_object_b = object_b_v1["objects"] |> hd()

    atomic_batch = %{
      "source" => source(),
      "idempotency_key" => "atomic-stale",
      "schema_version" => 1,
      "objects" => [object_a_v2, stale_object_b]
    }

    assert {:ok, accepted} = Ingest.accept_batch(atomic_batch)

    assert {:error, %{"code" => "stale_revision"}} =
             Ingest.project_batch(accepted["id"])

    assert [["apple-hrv-1", 1], ["apple-hrv-2", 2]] =
             query!(
               "SELECT external_id, revision FROM health_source_objects WHERE is_current = 1 ORDER BY external_id"
             )

    assert [[0]] =
             query!(
               "SELECT COUNT(*) FROM health_observations o JOIN health_source_objects so ON so.id = o.source_object_id WHERE so.external_id = 'apple-hrv-1' AND so.revision = 2"
             )
  end

  test "an explicit tombstone removes current projections and replays idempotently" do
    assert {:ok, _} = Ingest.ingest_batch(command("revision-1", 1, 35.0))

    tombstone = %{
      "source" => source(),
      "idempotency_key" => "delete-2",
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "quantity_sample",
          "external_id" => "apple-hrv-1",
          "revision" => 2,
          "operation" => "delete",
          "provider_revision" => "anchor-2"
        }
      ]
    }

    assert {:ok,
            %{
              "status" => "projected",
              "object_count" => 1,
              "projected_count" => 1
            } = projected} = Ingest.ingest_batch(tombstone)

    assert {:ok, %{"days" => [%{"status" => "missing"}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             Ingest.ingest_batch(tombstone)

    assert same_id == projected["id"]

    assert [[2, "tombstoned", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE is_current = 1"
             )

    assert {:ok, _} = Ingest.ingest_batch(command("resurrect-3", 3, 48.0))

    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => %{"value" => 48.0}}]}} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    stale_tombstone = Map.put(tombstone, "idempotency_key", "stale-delete-2")
    assert {:ok, stale_receipt} = Ingest.accept_batch(stale_tombstone)

    assert {:error, %{"code" => "stale_revision"}} =
             Ingest.project_batch(stale_receipt["id"])

    assert [[3, "projected", 1]] =
             query!(
               "SELECT revision, projection_state, is_current FROM health_source_objects WHERE is_current = 1"
             )
  end

  test "one connection accepts pull and push deliveries without duplicating source evidence" do
    pull =
      command("same-lane-key", 1, 44.0)
      |> put_in(["source", "transport_kind"], "cloud_pull")

    push =
      command("same-lane-key", 1, 44.0)
      |> put_in(["source", "transport_kind"], "device_push")

    assert {:ok, %{"transport_kind" => "cloud_pull"}} = Ingest.ingest_batch(pull)
    assert {:ok, %{"status" => "accepted"} = accepted_push} = Ingest.accept_batch(push)

    assert {:ok,
            %{
              "days" => [
                %{
                  "selected" => %{
                    "source" => %{"transport_kinds" => ["cloud_pull"]}
                  }
                }
              ]
            }} = Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")

    assert {:ok, %{"transport_kind" => "device_push"}} =
             Ingest.project_batch(accepted_push["id"])

    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_instances")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batch_objects")

    assert {:ok,
            %{
              "days" => [
                %{
                  "selected" => %{
                    "source" => %{"transport_kinds" => ["cloud_pull", "device_push"]}
                  }
                }
              ]
            }} = Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")
  end

  test "an explicit null device is normalized without inventing device provenance" do
    without_device =
      command("without-device", 1, 44.0)
      |> put_in(["objects", Access.at(0), "device_id"], nil)

    assert {:ok, _} = Ingest.ingest_batch(without_device)
    assert [[""]] = query!("SELECT device_id FROM health_source_objects")

    assert {:ok,
            %{
              "days" => [
                %{"selected" => %{"source" => %{"device_ref" => nil}}}
              ]
            }} = Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01")
  end

  test "projected count tracks source objects rather than their child rows" do
    multi_child =
      update_in(command("multi-child", 1, 42.0), ["objects", Access.at(0), "observations"], fn [
                                                                                                 first
                                                                                               ] ->
        [first, %{first | "key" => "sdnn-second", "value" => 43.0}]
      end)

    assert {:ok, %{"object_count" => 1, "projected_count" => 1}} =
             Ingest.ingest_batch(multi_child)

    assert [[2]] = query!("SELECT COUNT(*) FROM health_observations")
  end

  test "a provider cannot project another provider's namespaced assessment" do
    mismatched =
      command("mismatched-assessment", 1, 42.0)
      |> put_in(["objects", Access.at(0), "producer"], "oura")
      |> put_in(["objects", Access.at(0), "observations"], [])
      |> put_in(
        ["objects", Access.at(0), "assessments"],
        [
          %{
            "key" => "recovery",
            "assessment_id" => "whoop.recovery_score",
            "value" => 80,
            "unit" => "score"
          }
        ]
      )

    assert {:ok, accepted} = Ingest.accept_batch(mismatched)

    assert {:error, %{"code" => "invalid_assessment_producer"}} =
             Ingest.project_batch(accepted["id"])

    assert [[0]] = query!("SELECT COUNT(*) FROM health_provider_assessments")
  end

  test "concurrent acceptance of one idempotency key creates one durable receipt" do
    results =
      1..8
      |> Task.async_stream(fn _ -> Ingest.accept_batch(command("concurrent", 1, 44.0)) end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, _}, &1))
    ids = Enum.map(results, fn {:ok, receipt} -> receipt["id"] end)
    assert [_id] = Enum.uniq(ids)
    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "batch transport references are optional, bounded, and durably receipted" do
    command =
      command("transport-ref", 1, 44.0)
      |> put_in(["source", "transport_ref"], "installation:pseudonymous-test-ref")

    assert {:ok, receipt} = Ingest.accept_batch(command)
    assert receipt["transport_ref"] == "installation:pseudonymous-test-ref"

    assert [["installation:pseudonymous-test-ref"]] =
             query!("SELECT transport_ref FROM health_ingest_batches")

    assert {:error, "invalid_string"} =
             command
             |> put_in(["source", "transport_ref"], String.duplicate("x", 129))
             |> Map.put("idempotency_key", "transport-ref-too-long")
             |> Ingest.accept_batch()
  end

  defp command(idempotency_key, revision, value) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "quantity_sample",
          "external_id" => "apple-hrv-1",
          "revision" => revision,
          "provider_revision" => "anchor-#{revision}",
          "producer" => "apple",
          "device_id" => "watch-ultra",
          "device_model" => "watch",
          "started_at" => "2026-07-31T22:00:00Z",
          "ended_at" => "2026-08-01T06:00:00Z",
          "local_date" => "2026-08-01",
          "time_semantics" => "sleep_day",
          "timezone" => "Europe/Berlin",
          "payload" => %{"sample_uuid" => "redacted-test-id"},
          "observations" => [
            %{
              "key" => "sdnn",
              "metric_id" => "hrv.sdnn",
              "value" => value,
              "unit" => "ms",
              "method" => "sdnn",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp source do
    %{
      "connector" => "apple_health",
      "connection_id" => "test-phone",
      "transport_kind" => "device_push"
    }
  end

  defp query!(sql) do
    %{rows: rows} = Repo.query!(sql, [])
    rows
  end
end
