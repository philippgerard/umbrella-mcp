defmodule Mcp.Health.AppleHealth.QuantitySeriesTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Health.AppleHealth.{Adapter, QuantitySeries, QuantitySeriesPruneWorker}
  alias Mcp.Health.{CanonicalHash, ProjectionWorker}
  alias Mcp.Repos.Health, as: Repo

  @installation_id "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @second_installation_id "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
  @series_uuid "11111111-1111-4111-8111-111111111111"
  @base_time ~U[2026-08-02 08:00:00Z]

  setup do
    owners =
      for repo <- [Repo, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_enqueue = Application.get_env(:mcp, :apple_health_projection_enqueue)
    previous_limits = Application.get_env(:mcp, :apple_health_series_staging_limits)
    previous_observer = Application.get_env(:mcp, :apple_health_series_hash_observer)

    on_exit(fn ->
      restore_env(:apple_health_projection_enqueue, previous_enqueue)
      restore_env(:apple_health_series_staging_limits, previous_limits)
      restore_env(:apple_health_series_hash_observer, previous_observer)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "5,001 points ingest durably in bounded chunks and remain evidence-only" do
    points = series_points(5_001)
    parent = parent(@series_uuid, length(points))

    [first | remaining] = Enum.chunk_every(points, 2_000)

    assert {:ok,
            %{
              "accepted" => true,
              "operation" => "accepted",
              "chunk_index" => 0,
              "point_offset" => 0,
              "point_count" => 2_000
            }} = put_chunk(parent, 0, 0, first)

    assert {:ok, %{"operation" => "duplicate"}} = put_chunk(parent, 0, 0, first)

    Enum.with_index(remaining, 1)
    |> Enum.reduce(2_000, fn {chunk, chunk_index}, point_offset ->
      assert {:ok, %{"operation" => "accepted"}} =
               put_chunk(parent, chunk_index, point_offset, chunk)

      point_offset + length(chunk)
    end)

    assert {:ok, receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-5001", [parent], 3)
             )

    assert receipt["object_count"] == 1
    assert :ok = ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => receipt["id"]}})
    assert [[1]] = query!("SELECT unmapped_count FROM health_ingest_batches")

    expected_hash = CanonicalHash.sha256(points)

    assert [["complete", 5_001, 3, ^expected_hash, source_object_id]] =
             query!(
               "SELECT status, expected_point_count, chunk_count, series_hash, source_object_id FROM health_apple_quantity_series"
             )

    assert is_integer(source_object_id)

    assert [[3, 5_001]] =
             query!("SELECT COUNT(*), SUM(point_count) FROM health_apple_quantity_series_chunks")

    assert [[1, 0]] =
             query!(
               "SELECT (SELECT COUNT(*) FROM health_source_objects), (SELECT COUNT(*) FROM health_observations)"
             )

    assert [[envelope_json]] = query!("SELECT envelope_json FROM health_source_objects")
    envelope = Jason.decode!(envelope_json)

    assert get_in(envelope, ["payload", "series_manifest"]) == %{
             "protocol" => "chunked-v1",
             "point_count" => 5_001,
             "chunk_count" => 3,
             "transport_count" => 1,
             "series_hash" => expected_hash
           }

    refute Map.has_key?(envelope["payload"], "series")
    refute envelope_json =~ "2026-08-02T09:00:00Z"
  end

  test "identical retries are idempotent while chunk and parent conflicts fail closed" do
    parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, %{"operation" => "accepted"}} = put_chunk(parent, 0, 0, [first])
    assert {:ok, %{"operation" => "duplicate"}} = put_chunk(parent, 0, 0, [first])

    assert {:error, "series_chunk_conflict"} =
             put_chunk(parent, 0, 0, [%{first | "value" => 73}])

    changed_parent = Map.put(parent, "value", 73)

    assert {:error, "series_header_conflict"} =
             put_chunk(changed_parent, 1, 1, [second])

    assert [[1]] = query!("SELECT COUNT(*) FROM health_apple_quantity_series_chunks")
  end

  test "a lost final PUT response retries as duplicate and the parent still binds" do
    parent = parent(@series_uuid, 2)
    points = series_points(2)

    assert {:ok, %{"operation" => "accepted"}} = put_chunk(parent, 0, 0, points)

    assert [["validated", validated_at, series_hash]] =
             query!("SELECT status, validated_at, series_hash FROM health_apple_quantity_series")

    assert is_integer(validated_at)
    assert is_binary(series_hash)

    assert {:ok, %{"operation" => "duplicate"}} = put_chunk(parent, 0, 0, points)

    assert [["validated", ^validated_at, ^series_hash]] =
             query!("SELECT status, validated_at, series_hash FROM health_apple_quantity_series")

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("lost-final-put-response", [parent], 3)
             )

    assert [["complete", source_object_id]] =
             query!("SELECT status, source_object_id FROM health_apple_quantity_series")

    assert is_integer(source_object_id)
  end

  test "chunk ranges stay inside the parent and may never overlap" do
    parent = parent(@series_uuid, 2)
    [first, second, third] = series_points(3)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first, second])

    assert {:error, "invalid_quantity_series_chunk"} =
             put_chunk(parent, 1, 2, [third])

    assert {:error, "series_finalized"} =
             put_chunk(parent, 1, 1, [second])

    assert [[1, 2]] =
             query!("SELECT COUNT(*), SUM(point_count) FROM health_apple_quantity_series_chunks")
  end

  test "each accepted chunk retains its installation transport lineage" do
    parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first])

    assert {:error, "series_prefix_missing"} =
             put_chunk(parent, 1, 1, [second], @second_installation_id)

    assert {:ok, %{"operation" => "duplicate"}} =
             put_chunk(parent, 0, 0, [first], @second_installation_id)

    assert {:ok, _receipt} =
             put_chunk(parent, 1, 1, [second], @second_installation_id)

    transport_rows =
      query!(
        "SELECT chunk_index, transport_ref FROM health_apple_quantity_series_chunk_transports ORDER BY chunk_index, transport_ref"
      )

    assert [[0, first_ref], [0, second_ref], [1, appended_ref]] = transport_rows
    assert first_ref != second_ref
    assert appended_ref in [first_ref, second_ref]
    assert Enum.all?([first_ref, second_ref], &String.starts_with?(&1, "installation:"))

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @second_installation_id,
               batch("cross-installation-series", [parent], 3)
             )
  end

  test "finalization requires contiguous indices and offsets plus global point ordering" do
    incomplete_parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, _receipt} = put_chunk(incomplete_parent, 0, 0, [first])

    assert {:error, "series_incomplete"} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-incomplete", [incomplete_parent], 3)
             )

    ordered_uuid = "22222222-2222-4222-8222-222222222222"
    ordered_parent = parent(ordered_uuid, 2)

    assert {:ok, _receipt} = put_chunk(ordered_parent, 0, 0, [second])
    assert {:ok, _receipt} = put_chunk(ordered_parent, 1, 1, [first])

    assert {:error, "invalid_quantity_series_order"} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-invalid-order", [ordered_parent], 3)
             )
  end

  test "tombstones invalidate staged evidence and block all later retries" do
    parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first])

    deletion = %{
      "kind" => "deleted",
      "uuid" => @series_uuid,
      "object_kind" => "quantity"
    }

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-delete", [deletion], 3)
             )

    assert [["tombstoned"]] = query!("SELECT status FROM health_apple_quantity_series")

    assert {:error, "source_object_tombstoned"} = put_chunk(parent, 1, 1, [second])

    assert {:error, "source_object_tombstoned"} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-after-delete", [parent], 3)
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_apple_quantity_series_chunks")
  end

  test "raw timezone mapping enrichment does not fork a staged series header" do
    parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first])

    enriched_parent =
      put_in(parent, ["metadata", "raw_time_zone"], "Europe/Berlin")

    assert {:ok, _receipt} = put_chunk(enriched_parent, 1, 1, [second])

    assert {:ok, receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-timezone-enriched", [enriched_parent], 3)
             )

    assert receipt["object_count"] == 1

    assert [["complete", 2, 1]] =
             query!(
               "SELECT series.status, series.expected_point_count, object.unmapped_count FROM health_apple_quantity_series series JOIN health_source_objects object ON object.id = series.source_object_id"
             )
  end

  test "staging quotas fail atomically without imposing a HealthKit point-count cap" do
    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 1,
      series_bytes: 1_000_000,
      source_bytes: 1_000_000,
      source_series: 10
    })

    parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first])

    assert {:error, "series_too_large"} =
             put_chunk(parent, 1, 1, [second])

    assert [["staging", 1, 1]] =
             query!(
               "SELECT series.status, COUNT(chunk.chunk_index), SUM(chunk.point_count) FROM health_apple_quantity_series series JOIN health_apple_quantity_series_chunks chunk ON chunk.series_id = series.id GROUP BY series.id"
             )
  end

  test "source staging capacity is retryable after another series completes uploading" do
    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 10,
      series_bytes: 1_000_000,
      source_bytes: 2_000_000,
      source_series: 1
    })

    points = series_points(2)
    first_parent = parent(@series_uuid, 2)
    second_uuid = "55555555-5555-4555-8555-555555555555"
    second_parent = parent(second_uuid, 2)

    assert {:ok, _receipt} = put_chunk(first_parent, 0, 0, [hd(points)])

    assert {:error, "series_source_capacity"} =
             put_chunk(second_parent, 0, 0, [hd(points)])

    assert {:ok, _receipt} = put_chunk(first_parent, 1, 1, [List.last(points)])

    assert {:ok, %{"operation" => "accepted"}} =
             put_chunk(second_parent, 0, 0, [hd(points)])

    assert [[^second_uuid, "staging"], [@series_uuid, "validated"]] =
             query!(
               "SELECT external_id, status FROM health_apple_quantity_series ORDER BY external_id DESC"
             )
  end

  test "whole-series admission prevents partial-series byte deadlock" do
    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 10,
      series_bytes: 2_000,
      source_bytes: 2_000,
      source_series: 100
    })

    points = series_points(2)
    first_parent = parent(@series_uuid, 2)
    second_uuid = "55555555-5555-4555-8555-555555555555"
    second_parent = parent(second_uuid, 2)

    assert {:ok, _receipt} = put_chunk(first_parent, 0, 0, [hd(points)])

    assert {:error, "series_source_capacity"} =
             put_chunk(second_parent, 0, 0, [hd(points)])

    assert [[@series_uuid]] = query!("SELECT external_id FROM health_apple_quantity_series")

    assert {:ok, _receipt} = put_chunk(first_parent, 1, 1, [List.last(points)])
    assert [["validated"]] = query!("SELECT status FROM health_apple_quantity_series")

    assert {:ok, _receipt} = put_chunk(second_parent, 0, 0, [hd(points)])
  end

  test "two concurrent 60-series lane batches progress through a 100-series staging limit" do
    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 10,
      series_bytes: 1_000_000,
      source_bytes: 2_000_000,
      source_series: 100
    })

    points = series_points(2)

    [first_lane, second_lane] =
      1..120
      |> Enum.map(&parent(numbered_uuid(&1), 2))
      |> Enum.chunk_every(60)

    caller = self()

    tasks =
      Enum.map([first_lane, second_lane], fn parents ->
        Task.async(fn ->
          send(caller, {:lane_ready, self()})
          receive do: (:start -> :ok)

          Enum.map(parents, fn series_parent ->
            put_chunk(series_parent, 0, 0, points)
          end)
        end)
      end)

    task_pids = Enum.map(tasks, & &1.pid)
    assert_receive {:lane_ready, first_pid}
    assert_receive {:lane_ready, second_pid}
    assert Enum.sort([first_pid, second_pid]) == Enum.sort(task_pids)
    Enum.each(task_pids, &send(&1, :start))

    upload_results = Enum.flat_map(tasks, &Task.await(&1, 30_000))

    assert length(upload_results) == 120
    assert Enum.all?(upload_results, &match?({:ok, %{"operation" => "accepted"}}, &1))

    assert [[0, 120]] =
             query!(
               "SELECT COUNT(*) FILTER (WHERE status = 'staging'), COUNT(*) FILTER (WHERE status = 'validated') FROM health_apple_quantity_series"
             )

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("concurrent-series-lane-a", first_lane, 3)
             )

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("concurrent-series-lane-b", second_lane, 3)
             )

    assert [[120]] =
             query!("SELECT COUNT(*) FROM health_apple_quantity_series WHERE status = 'complete'")
  end

  test "any forward cursor gap returns an explicit replay signal" do
    parent = parent(@series_uuid, 4)
    [first, second, _third, fourth] = series_points(4)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first])

    assert {:error, "series_prefix_missing"} =
             put_chunk(parent, 3, 3, [fourth])

    assert {:ok, %{"operation" => "duplicate"}} = put_chunk(parent, 0, 0, [first])
    assert {:ok, %{"operation" => "accepted"}} = put_chunk(parent, 1, 1, [second])
  end

  test "stale unbound staging is pruned and both resume paths return explicit reset signals" do
    parent = parent(@series_uuid, 2)
    [first, second] = series_points(2)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, [first])
    Repo.query!("UPDATE health_apple_quantity_series SET updated_at = 0")

    replacement_uuid = "44444444-4444-4444-8444-444444444444"
    replacement = parent(replacement_uuid, 2)
    assert {:ok, _receipt} = put_chunk(replacement, 0, 0, [first])

    assert [[^replacement_uuid]] =
             query!("SELECT external_id FROM health_apple_quantity_series")

    assert {:error, "series_incomplete"} =
             Adapter.submit_batch(
               @installation_id,
               batch("pruned-series-parent", [parent], 3)
             )

    assert {:error, "series_prefix_missing"} = put_chunk(parent, 1, 1, [second])

    assert [[^replacement_uuid]] =
             query!("SELECT external_id FROM health_apple_quantity_series")
  end

  test "multiple stale rows release capacity in a committed cleanup before retry" do
    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 10,
      series_bytes: 1_000_000,
      source_bytes: 3_000_000,
      source_series: 3
    })

    [first | _remaining] = series_points(2)

    Enum.each(1..3, fn index ->
      assert {:ok, _receipt} =
               put_chunk(parent(numbered_uuid(200 + index), 2), 0, 0, [first])
    end)

    Repo.query!("UPDATE health_apple_quantity_series SET updated_at = 0")

    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 10,
      series_bytes: 1_000_000,
      source_bytes: 1_000_000,
      source_series: 1
    })

    fresh_uuid = numbered_uuid(300)
    assert {:ok, _receipt} = put_chunk(parent(fresh_uuid, 2), 0, 0, [first])

    assert [[^fresh_uuid, "staging"]] =
             query!("SELECT external_id, status FROM health_apple_quantity_series")
  end

  test "abandoned validated rows expire and can replay from chunk zero" do
    points = series_points(2)
    first_parent = parent(numbered_uuid(401), 2)
    second_parent = parent(numbered_uuid(402), 2)

    assert {:ok, _receipt} = put_chunk(first_parent, 0, 0, points)
    assert {:ok, _receipt} = put_chunk(second_parent, 0, 0, points)

    assert [[2]] =
             query!(
               "SELECT COUNT(*) FROM health_apple_quantity_series WHERE status = 'validated'"
             )

    Repo.query!("UPDATE health_apple_quantity_series SET updated_at = 0")

    fresh_parent = parent(numbered_uuid(403), 2)
    assert {:ok, _receipt} = put_chunk(fresh_parent, 0, 0, [hd(points)])

    assert {:error, "series_incomplete"} =
             Adapter.submit_batch(
               @installation_id,
               batch("expired-validated-parent", [first_parent], 3)
             )

    assert {:ok, %{"operation" => "accepted"}} = put_chunk(first_parent, 0, 0, points)

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("replayed-validated-parent", [first_parent], 3)
             )

    assert [["complete"]] =
             query!(
               "SELECT status FROM health_apple_quantity_series WHERE external_id = ?",
               [first_parent["uuid"]]
             )
  end

  test "snapshot hashing holds no immediate write lock and compare-and-finalize is atomic" do
    parent = parent(@series_uuid, 3)
    points = series_points(3)
    assert {:ok, _receipt} = put_chunk(parent, 0, 0, Enum.take(points, 2))

    Application.put_env(:mcp, :apple_health_series_hash_observer, fn snapshot ->
      extra_points = [List.last(series_points(4))]
      points_json = CanonicalHash.canonical_json(extra_points)
      points_hash = CanonicalHash.sha256(extra_points)

      Task.async(fn ->
        Repo.query!(
          """
          INSERT INTO health_apple_quantity_series_chunks (
            series_id, chunk_index, point_offset, point_count, points_hash, points_json,
            first_started_at_us, last_started_at_us, received_at
          ) VALUES (?, 2, 3, 1, ?, ?, ?, ?, ?)
          """,
          [
            snapshot.series_id,
            points_hash,
            points_json,
            DateTime.to_unix(DateTime.add(@base_time, 3, :second), :microsecond),
            DateTime.to_unix(DateTime.add(@base_time, 3, :second), :microsecond),
            System.system_time(:millisecond)
          ]
        )
      end)
      |> Task.await(2_000)
    end)

    assert {:ok, %{"operation" => "accepted"}} =
             put_chunk(parent, 1, 2, [List.last(points)])

    assert {:error, "series_incomplete"} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-snapshot-race", [parent], 3)
             )

    assert [["staging", nil, nil]] =
             query!("SELECT status, series_hash, validated_at FROM health_apple_quantity_series")
  end

  test "scheduled pruning is bounded to stale unbound staging or validated evidence" do
    points = series_points(2)

    stale_uuid = "66666666-6666-4666-8666-666666666666"
    stale_parent = parent(stale_uuid, 2)
    assert {:ok, _receipt} = put_chunk(stale_parent, 0, 0, [hd(points)])

    validated_uuid = "77777777-7777-4777-8777-777777777777"
    validated_parent = parent(validated_uuid, 2)
    assert {:ok, _receipt} = put_chunk(validated_parent, 0, 0, points)
    assert {:ok, [_prepared], [_binding]} = QuantitySeries.prepare_records([validated_parent], 3)

    complete_uuid = "88888888-8888-4888-8888-888888888888"
    complete_parent = parent(complete_uuid, 2)
    assert {:ok, _receipt} = put_chunk(complete_parent, 0, 0, points)

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("scheduled-prune-complete", [complete_parent], 3)
             )

    tombstoned_uuid = "99999999-9999-4999-8999-999999999999"
    tombstoned_parent = parent(tombstoned_uuid, 2)
    assert {:ok, _receipt} = put_chunk(tombstoned_parent, 0, 0, [hd(points)])

    assert {:ok, _receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch(
                 "scheduled-prune-tombstone",
                 [
                   %{
                     "kind" => "deleted",
                     "uuid" => tombstoned_uuid,
                     "object_kind" => "quantity"
                   }
                 ],
                 3
               )
             )

    Repo.query!("UPDATE health_apple_quantity_series SET updated_at = 0")

    assert :ok = QuantitySeriesPruneWorker.perform(%Oban.Job{args: %{}})

    assert [[^complete_uuid, "complete"], [^tombstoned_uuid, "tombstoned"]] =
             query!(
               "SELECT external_id, status FROM health_apple_quantity_series ORDER BY external_id"
             )

    refute Enum.any?(
             query!("SELECT external_id FROM health_apple_quantity_series"),
             &(&1 == [stale_uuid])
           )
  end

  test "an exact parent replay never rewrites the original completion audit time" do
    parent = parent(@series_uuid, 2)
    points = series_points(2)
    batch = batch("stable-series-completion", [parent], 3)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, points)
    assert {:ok, first} = Adapter.submit_batch(@installation_id, batch)

    Repo.query!("UPDATE health_apple_quantity_series SET completed_at = 1234")

    assert {:ok, %{"id" => replay_id, "operation" => "duplicate"}} =
             Adapter.submit_batch(@installation_id, batch)

    assert replay_id == first["id"]
    assert [[1234]] = query!("SELECT completed_at FROM health_apple_quantity_series")
  end

  test "an exact accepted parent replay remains idempotent after a later tombstone" do
    parent = parent(@series_uuid, 2)
    original_batch = batch("series-parent-before-delete", [parent], 3)

    assert {:ok, _receipt} = put_chunk(parent, 0, 0, series_points(2))
    assert {:ok, original_receipt} = Adapter.submit_batch(@installation_id, original_batch)

    deletion = %{
      "kind" => "deleted",
      "uuid" => @series_uuid,
      "object_kind" => "quantity"
    }

    assert {:ok, deletion_receipt} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-delete-after-parent", [deletion], 3)
             )

    assert deletion_receipt["id"] != original_receipt["id"]

    source_objects_before_replay =
      query!(
        "SELECT id, revision, operation, projection_state, is_current, accepted_batch_id FROM health_source_objects ORDER BY revision, id"
      )

    assert [[_, 1, "upsert", "accepted", 0, _], [_, 2, "delete", "accepted", 0, _]] =
             source_objects_before_replay

    assert [["tombstoned", source_object_id, tombstoned_at, updated_at, completed_at]] =
             manifest_before_replay =
             query!(
               "SELECT status, source_object_id, tombstoned_at, updated_at, completed_at FROM health_apple_quantity_series"
             )

    assert is_integer(source_object_id)
    assert is_integer(tombstoned_at)
    assert is_integer(updated_at)
    assert is_integer(completed_at)

    assert {:ok, replay_receipt} = Adapter.submit_batch(@installation_id, original_batch)
    assert replay_receipt["id"] == original_receipt["id"]
    assert replay_receipt["operation"] == "duplicate"

    assert Map.drop(replay_receipt, ["operation", "queue_state", "object_revisions"]) ==
             Map.drop(original_receipt, ["operation", "queue_state", "object_revisions"])

    assert query!(
             "SELECT status, source_object_id, tombstoned_at, updated_at, completed_at FROM health_apple_quantity_series"
           ) == manifest_before_replay

    assert query!(
             "SELECT id, revision, operation, projection_state, is_current, accepted_batch_id FROM health_source_objects ORDER BY revision, id"
           ) == source_objects_before_replay

    assert {:error, %{"code" => "source_object_tombstoned"}} =
             Adapter.submit_batch(
               @installation_id,
               batch("different-series-parent-after-delete", [parent], 3)
             )

    changed_parent = put_in(parent, ["metadata", "raw_time_zone"], "Europe/Berlin")

    assert {:error, "idempotency_conflict"} =
             Adapter.submit_batch(
               @installation_id,
               batch("series-parent-before-delete", [changed_parent], 3)
             )

    assert query!(
             "SELECT status, source_object_id, tombstoned_at, updated_at, completed_at FROM health_apple_quantity_series"
           ) == manifest_before_replay

    assert query!(
             "SELECT id, revision, operation, projection_state, is_current, accepted_batch_id FROM health_source_objects ORDER BY revision, id"
           ) == source_objects_before_replay
  end

  defp put_chunk(
         parent,
         chunk_index,
         point_offset,
         points,
         installation_id \\ @installation_id
       ) do
    Adapter.put_quantity_series_chunk(
      installation_id,
      %{
        "schema_version" => 3,
        "chunk_index" => chunk_index,
        "point_offset" => point_offset,
        "parent" => parent,
        "points" => points
      }
    )
  end

  defp parent(uuid, count) do
    %{
      "kind" => "quantity",
      "uuid" => uuid,
      "type" => "HKQuantityTypeIdentifierHeartRate",
      "value" => 72,
      "unit" => "count/min",
      "count" => count,
      "start_at" => "2026-08-02T10:00:00+02:00",
      "end_at" => "2026-08-02T12:00:00+02:00",
      "source" => %{
        "bundle_id" => "com.apple.health",
        "version" => "26.0",
        "product_type" => "Watch9,1",
        "os_version" => "26.0"
      },
      "device" => %{"manufacturer" => "Apple Inc.", "model" => "Apple Watch"},
      "metadata" => %{"time_zone" => "Europe/Berlin"},
      "series_ref" => %{"protocol" => "chunked-v1"}
    }
  end

  defp series_points(count) do
    Enum.map(0..(count - 1), fn index ->
      sampled_at = @base_time |> DateTime.add(index, :second) |> DateTime.to_iso8601()
      %{"value" => 70 + rem(index, 5), "start_at" => sampled_at, "end_at" => sampled_at}
    end)
  end

  defp numbered_uuid(number) when is_integer(number) and number >= 0 do
    suffix = number |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(12, "0")
    "10000000-0000-4000-8000-#{suffix}"
  end

  defp batch(batch_id, records, schema_version) do
    %{"schema_version" => schema_version, "batch_id" => batch_id, "records" => records}
  end

  defp query!(sql, params \\ []), do: Repo.query!(sql, params).rows

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
