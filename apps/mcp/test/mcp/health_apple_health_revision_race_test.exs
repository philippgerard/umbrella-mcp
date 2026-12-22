defmodule Mcp.Health.AppleHealthRevisionRaceTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.{Ingest, ProjectionWorker}
  alias Mcp.Repos.Health, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "new A-B-A delivery requires the current head while an accepted old batch stays historical" do
    assert {:ok, first} = accept("content-a", [content_object("workout-a", 60)])
    assert {:ok, %{"status" => "projected"}} = Ingest.project_batch(first["id"])

    assert {:ok, second} = accept("content-b", [content_object("workout-a", 80, 1)])
    assert {:ok, %{"status" => "projected"}} = Ingest.project_batch(second["id"])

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
            }} =
             accept("unseen-stale-content", [content_object("workout-a", 90, 1)])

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
            }} = accept("content-a-replay", [content_object("workout-a", 60)])

    assert {:ok, restored} =
             accept("content-a-replay", [content_object("workout-a", 60, 2)])

    assert [%{"ordinal" => 0, "revision" => 3, "disposition" => "head"}] =
             Ingest.get_batch_object_revisions(restored["id"])

    assert {:ok, %{"status" => "projected", "projected_count" => 1}} =
             Ingest.project_batch(restored["id"])

    assert {:ok, %{"id" => original_id, "operation" => "duplicate"}} =
             accept("content-a", [content_object("workout-a", 60)])

    assert original_id == first["id"]

    assert [%{"ordinal" => 0, "revision" => 1, "disposition" => "historical"}] =
             Ingest.get_batch_object_revisions(original_id)

    assert [[1], [2], [3]] =
             query!(
               "SELECT revision FROM health_source_objects WHERE external_id = ? ORDER BY revision",
               ["workout-a"]
             )

    assert [[3, "projected", 1]] = current_object("workout-a")
    assert [[60.0]] = current_values("workout-a")

    assert [[0]] =
             query!(
               "SELECT COUNT(*) FROM health_source_objects WHERE envelope_json LIKE '%base_revision%'"
             )
  end

  test "an acknowledged base can intentionally restore historical composite content" do
    assert {:ok, first} = accept("restore-a", [content_object("workout-a", 60)])
    assert {:ok, _receipt} = Ingest.project_batch(first["id"])

    assert {:ok, second} = accept("restore-b", [content_object("workout-a", 80, 1)])
    assert {:ok, _receipt} = Ingest.project_batch(second["id"])

    assert {:ok, restored} = accept("restore-a-intentional", [content_object("workout-a", 60, 2)])
    assert {:ok, _receipt} = Ingest.project_batch(restored["id"])

    assert [
             %{"ordinal" => 0, "revision" => 3, "disposition" => "head"}
           ] = Ingest.get_batch_object_revisions(restored["id"])

    assert [[1], [2], [3]] =
             query!(
               "SELECT revision FROM health_source_objects WHERE external_id = ? ORDER BY revision",
               ["workout-a"]
             )

    assert [[3, "projected", 1]] = current_object("workout-a")
    assert [[60.0]] = current_values("workout-a")

    assert [[2]] =
             query!("""
             SELECT COUNT(DISTINCT source_hash)
             FROM health_source_objects
             WHERE external_id = 'workout-a'
             """)
  end

  test "an unseen composite with a nonzero base returns the documented recovery hint" do
    assert {:error,
            %{
              "code" => "stale_base_revision",
              "revision_hints" => [
                %{
                  "ordinal" => 0,
                  "expected_base_revision" => 0,
                  "disposition" => "reread_and_retry"
                }
              ]
            }} =
             accept("unseen-nonzero-base", [content_object("workout-unseen", 60, 7)])

    assert [[0]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
  end

  test "mixed batch idempotency is stable across a server mapping-version change" do
    original = command("mapping-stable", [content_object("workout-a", 60)])

    assert {:ok, first} = Ingest.accept_mixed_batch(original)

    remapped =
      put_in(
        original,
        ["objects", Access.at(0), "mapping_version"],
        2
      )

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             Ingest.accept_mixed_batch(remapped)

    assert same_id == first["id"]

    assert [[1, 1]] =
             query!("SELECT revision, mapping_version FROM health_source_objects")
  end

  test "a tombstone cannot be undone by a historical or novel later upsert" do
    original = content_object("workout-a", 60)

    assert {:ok, upsert} = accept("before-delete", [original])
    assert {:ok, _receipt} = Ingest.project_batch(upsert["id"])

    assert {:ok, deletion} = accept("delete", [tombstone("workout-a")])
    assert {:ok, _receipt} = Ingest.project_batch(deletion["id"])

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             accept("before-delete", [original])

    assert same_id == upsert["id"]

    assert {:error,
            %{
              "code" => "source_object_tombstoned",
              "revision_hints" => [%{"ordinal" => 0, "disposition" => "tombstoned"}]
            }} =
             accept("stale-after-delete", [original])

    assert [[2, "tombstoned", 1]] = current_object("workout-a")
    assert [] = current_values("workout-a")

    assert {:error,
            %{
              "code" => "source_object_tombstoned",
              "revision_hints" => [%{"ordinal" => 0, "disposition" => "tombstoned"}]
            }} =
             accept("novel-after-delete", [content_object("workout-a", 90, 2)])

    assert [[2]] =
             query!(
               "SELECT COUNT(*) FROM health_source_objects WHERE external_id = ?",
               ["workout-a"]
             )

    assert [[2]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
  end

  test "concurrent sibling updates cannot both satisfy one base revision" do
    assert {:ok, _first} = accept("concurrent-base", [content_object("workout-a", 60)])

    results =
      [{"concurrent-left", 70}, {"concurrent-right", 80}]
      |> Task.async_stream(
        fn {batch_id, value} ->
          accept(batch_id, [content_object("workout-a", value, 1)])
        end,
        max_concurrency: 2,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert 1 == Enum.count(results, &match?({:ok, _receipt}, &1))

    assert 1 ==
             Enum.count(results, fn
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
                }} ->
                 true

               _other ->
                 false
             end)

    assert [[1], [2]] =
             query!(
               "SELECT revision FROM health_source_objects WHERE external_id = ? ORDER BY revision",
               ["workout-a"]
             )
  end

  test "immutable Apple UUIDs reject mutation and remain deleted after an exact replay" do
    original = immutable_object("quantity-a", 60)

    assert {:ok, upsert} = accept("immutable-upsert", [original])
    assert {:ok, _receipt} = Ingest.project_batch(upsert["id"])

    assert {:error, "source_revision_conflict"} =
             accept("immutable-mutation", [immutable_object("quantity-a", 90)])

    assert {:ok, deletion} =
             accept("immutable-delete", [tombstone("quantity-a", "apple_health.quantity_sample")])

    assert {:ok, _receipt} = Ingest.project_batch(deletion["id"])

    assert {:ok, %{"id" => same_id, "operation" => "duplicate"}} =
             accept("immutable-upsert", [original])

    assert same_id == upsert["id"]

    assert {:error,
            %{
              "code" => "source_object_tombstoned",
              "revision_hints" => [%{"ordinal" => 0, "disposition" => "tombstoned"}]
            }} =
             accept("immutable-replay", [original])

    assert [[2, "tombstoned", 1]] = current_object("quantity-a")
    assert [] = current_values("quantity-a")
  end

  test "worker projects independent older objects after a newer revision ran first" do
    assert {:ok, older} =
             accept("older-a-b", [
               content_object("workout-a", 60),
               content_object("workout-b", 70)
             ])

    assert {:ok, newer} = accept("newer-a", [content_object("workout-a", 80, 1)])

    assert :ok = ProjectionWorker.perform(job(newer["id"]))
    assert :ok = ProjectionWorker.perform(job(older["id"]))

    assert [[1, "superseded", 0], [2, "projected", 1]] =
             query!(
               """
               SELECT revision, projection_state, is_current
               FROM health_source_objects
               WHERE external_id = ?
               ORDER BY revision
               """,
               ["workout-a"]
             )

    assert [[1, "projected", 1]] = current_object("workout-b")
    assert [[70.0]] = current_values("workout-b")

    assert [["projected", 1, nil], ["projected", 1, nil]] =
             query!("""
             SELECT status, projected_count, failure_code
             FROM health_ingest_batches
             ORDER BY id
             """)

    assert [[0]] =
             query!("SELECT COUNT(*) FROM health_ingest_batches WHERE status = 'failed'")
  end

  test "Apple projection jobs use the single-concurrency health queue" do
    job_changeset = ProjectionWorker.new(%{"batch_id" => 1})
    assert Ecto.Changeset.get_change(job_changeset, :queue) == "health_projection"
    assert Application.fetch_env!(:mcp, Oban)[:queues][:health_projection] == 1
  end

  defp accept(idempotency_key, objects) do
    idempotency_key
    |> command(objects)
    |> Ingest.accept_mixed_batch()
  end

  defp command(idempotency_key, objects) do
    %{
      "source" => %{
        "connector" => "apple_health",
        "connection_id" => "account:apple-health-race-test",
        "transport_kind" => "device_push",
        "transport_ref" => "installation:apple-health-race-test"
      },
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => objects
    }
  end

  defp content_object(external_id, value, base_revision \\ 0) do
    %{
      "resource_kind" => "apple_health.workout",
      "external_id" => external_id,
      "revision" => 1,
      "revision_mode" => "content",
      "base_revision" => base_revision,
      "mapping_version" => 1,
      "producer" => "apple",
      "device_id" => "device:test-watch",
      "started_at" => "2026-08-02T08:00:00Z",
      "ended_at" => "2026-08-02T08:00:00Z",
      "local_date" => "2026-08-02",
      "time_semantics" => "instant",
      "payload" => %{"kind" => "workout", "value" => value},
      "observations" => [
        %{
          "key" => "heart-rate",
          "metric_id" => "heart_rate.sample",
          "value" => value,
          "unit" => "bpm",
          "method" => "device_sample",
          "completeness" => "unknown"
        }
      ]
    }
  end

  defp immutable_object(external_id, value) do
    external_id
    |> content_object(value)
    |> Map.put("resource_kind", "apple_health.quantity_sample")
    |> Map.put("revision_mode", "immutable")
  end

  defp tombstone(external_id, resource_kind \\ "apple_health.workout") do
    %{
      "resource_kind" => resource_kind,
      "external_id" => external_id,
      "revision" => 1,
      "revision_mode" => "content",
      "mapping_version" => 1,
      "operation" => "delete",
      "provider_revision" => nil
    }
  end

  defp current_object(external_id) do
    query!(
      """
      SELECT revision, projection_state, is_current
      FROM health_source_objects
      WHERE external_id = ? AND is_current = 1
      """,
      [external_id]
    )
  end

  defp current_values(external_id) do
    query!(
      """
      SELECT observation.value
      FROM health_observations observation
      JOIN health_source_objects object ON object.id = observation.source_object_id
      WHERE object.external_id = ? AND object.is_current = 1
      """,
      [external_id]
    )
  end

  defp job(batch_id), do: %Oban.Job{args: %{"batch_id" => batch_id}}

  defp query!(sql, params \\ []), do: Repo.query!(sql, params).rows
end
