defmodule McpWeb.AppleHealthControllerTest do
  use McpWeb.ConnCase, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Health.ProjectionWorker
  alias Mcp.Repos.Health, as: Repo

  @token String.duplicate("t", 32)
  @installation_id "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @second_installation_id "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

  setup do
    previous_token = Application.get_env(:mcp, :apple_health_ingest_token)
    previous_enqueue = Application.get_env(:mcp, :apple_health_projection_enqueue)
    previous_series_limits = Application.get_env(:mcp, :apple_health_series_staging_limits)
    Application.put_env(:mcp, :apple_health_ingest_token, @token)

    on_exit(fn ->
      restore_env(:apple_health_ingest_token, previous_token)
      restore_env(:apple_health_projection_enqueue, previous_enqueue)
      restore_env(:apple_health_series_staging_limits, previous_series_limits)
    end)

    :ok
  end

  test "accepts one bounded batch, returns only receipt metadata, and is retry-safe", %{
    conn: conn
  } do
    conn = post_batch(conn, payload())

    assert %{
             "accepted" => true,
             "receipt_id" => receipt_id,
             "status" => "accepted",
             "operation" => "accepted",
             "queue_state" => "queued",
             "object_count" => 1,
             "projected_count" => 0,
             "unmapped_count" => 0,
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => 1, "disposition" => "head"}
             ]
           } = json_response(conn, 202)

    refute conn.resp_body =~ @token
    refute conn.resp_body =~ "heart-rate-object"
    refute conn.resp_body =~ "11111111-1111-4111-8111-111111111111"

    assert [job] = all_enqueued(worker: ProjectionWorker)
    assert job.args == %{"batch_id" => receipt_id}

    assert :ok = ProjectionWorker.perform(%Oban.Job{args: job.args})

    replay = post_batch(build_conn(), payload())

    assert %{
             "receipt_id" => ^receipt_id,
             "status" => "projected",
             "operation" => "duplicate",
             "queue_state" => "not_needed"
           } = json_response(replay, 200)

    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_observations").rows
  end

  test "installation identity is a required header and never accepted from JSON", %{conn: conn} do
    body = Map.put(payload(), "installation_id", @installation_id)

    response =
      conn
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/health/apple/batches", body)

    assert json_response(response, 400)["error"] == "missing_installation_id"
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
  end

  test "idempotency conflicts return 409 without changing accepted evidence", %{conn: conn} do
    assert post_batch(conn, payload()) |> json_response(202)

    changed = put_in(payload(), ["records", Access.at(0), "value"], 73)
    response = post_batch(build_conn(), changed)

    assert json_response(response, 409)["error"] == "idempotency_conflict"
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_source_objects").rows
  end

  test "composite corrections use only response-visible revision acknowledgements", %{conn: conn} do
    first = post_batch(conn, workout_payload("workout-http-v1", 0, 420.0))

    assert %{
             "receipt_id" => first_receipt_id,
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => first_revision, "disposition" => "head"}
             ]
           } = json_response(first, 202)

    assert first_revision == 1
    assert :ok = ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => first_receipt_id}})

    second =
      post_batch(
        build_conn(),
        workout_payload("workout-http-v2", first_revision, 450.0)
      )

    assert %{
             "receipt_id" => second_receipt_id,
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => second_revision, "disposition" => "head"}
             ]
           } = json_response(second, 202)

    assert second_revision == 2
    assert :ok = ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => second_receipt_id}})

    mixed_stale_payload =
      workout_payload("fresh-install-update", 0, 475.0)
      |> update_in(["records"], fn [stale_workout] ->
        [hd(payload()["records"]), stale_workout]
      end)

    stale =
      post_batch(
        build_conn(),
        mixed_stale_payload,
        @second_installation_id
      )

    assert %{
             "error" => "stale_base_revision",
             "revision_hints" => [
               %{
                 "ordinal" => 1,
                 "expected_base_revision" => expected_base_revision,
                 "disposition" => "reread_and_retry"
               }
             ]
           } = json_response(stale, 409)

    assert expected_base_revision == second_revision

    assert [[0]] =
             Repo.query!(
               "SELECT COUNT(*) FROM health_source_objects WHERE external_id = ?",
               [hd(payload()["records"])["uuid"]]
             ).rows

    recovered =
      post_batch(
        build_conn(),
        workout_payload("fresh-install-update", expected_base_revision, 475.0),
        @second_installation_id
      )

    assert %{
             "receipt_id" => recovered_receipt_id,
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => 3, "disposition" => "head"}
             ]
           } = json_response(recovered, 202)

    assert :ok =
             ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => recovered_receipt_id}})

    assert [[1, "superseded", 0], [2, "superseded", 0], [3, "projected", 1]] =
             Repo.query!("""
             SELECT revision, projection_state, is_current
             FROM health_source_objects
             ORDER BY revision
             """).rows

    deleted =
      post_batch(
        build_conn(),
        deletion_payload(
          "workout-http-delete",
          "workout",
          "22222222-2222-4222-8222-222222222222"
        ),
        @second_installation_id
      )

    assert %{
             "receipt_id" => delete_receipt_id,
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => 4, "disposition" => "head"}
             ]
           } = json_response(deleted, 202)

    assert :ok = ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => delete_receipt_id}})

    exact_old_retry = post_batch(build_conn(), workout_payload("workout-http-v1", 0, 420.0))

    assert %{
             "operation" => "duplicate",
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => 1, "disposition" => "historical"}
             ]
           } = json_response(exact_old_retry, 200)

    blocked =
      post_batch(
        build_conn(),
        workout_payload("workout-http-after-delete", 4, 500.0),
        @second_installation_id
      )

    assert %{
             "error" => "source_object_tombstoned",
             "revision_hints" => [%{"ordinal" => 0, "disposition" => "tombstoned"}]
           } = json_response(blocked, 409)
  end

  test "a failed queue handoff returns a retryable receipt instead of success", %{conn: conn} do
    Application.put_env(:mcp, :apple_health_projection_enqueue, fn _batch_id ->
      {:error, :queue_unavailable}
    end)

    response = post_batch(conn, payload())

    assert %{
             "accepted" => true,
             "error" => "projection_queue_unavailable",
             "receipt_id" => receipt_id,
             "status" => "accepted",
             "queue_state" => "deferred",
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => 1, "disposition" => "head"}
             ]
           } = json_response(response, 503)

    assert is_integer(receipt_id)
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
    refute_enqueued(worker: ProjectionWorker)
  end

  test "the sensitive route and Health repository disable parameter logging" do
    routes = McpWeb.Router.__routes__()

    route =
      Enum.find(routes, fn route ->
        route.verb == :post and route.path == "/health/apple/batches"
      end)

    assert route.metadata.log == false

    series_route =
      Enum.find(routes, fn route ->
        route.verb == :put and route.path == "/health/apple/series/chunks"
      end)

    assert series_route.metadata.log == false
    refute series_route.path =~ ":uuid"
    refute series_route.path =~ ":chunk_index"
    assert Application.fetch_env!(:mcp, Mcp.Repos.Health)[:log] == false
  end

  test "missing, wrong, and unconfigured bearer fail before the controller", %{conn: conn} do
    assert conn
           |> put_req_header("x-apple-health-installation-id", @installation_id)
           |> post("/health/apple/batches", payload())
           |> json_response(401)

    assert build_conn()
           |> put_req_header("authorization", "Bearer wrong")
           |> put_req_header("x-apple-health-installation-id", @installation_id)
           |> post("/health/apple/batches", payload())
           |> json_response(401)

    Application.delete_env(:mcp, :apple_health_ingest_token)

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{@token}")
           |> put_req_header("x-apple-health-installation-id", @installation_id)
           |> post("/health/apple/batches", payload())
           |> json_response(503)

    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
  end

  test "the static series route authenticates before intake and never exposes a UUID in its URL",
       %{
         conn: conn
       } do
    parent = series_parent("11111111-1111-4111-8111-111111111111", 2)
    [first, second] = series_points(2)
    body = series_chunk(parent, 0, 0, [first, second])

    assert conn
           |> put_req_header("x-apple-health-installation-id", @installation_id)
           |> put("/health/apple/series/chunks", body)
           |> json_response(401)

    accepted = put_series_chunk(build_conn(), body)

    assert %{
             "accepted" => true,
             "operation" => "accepted",
             "chunk_index" => 0,
             "point_offset" => 0,
             "point_count" => 2
           } = json_response(accepted, 201)

    assert %{"operation" => "duplicate"} =
             build_conn()
             |> put_series_chunk(body)
             |> json_response(200)

    parent_batch = %{
      "schema_version" => 3,
      "batch_id" => "http-series-parent",
      "records" => [parent]
    }

    assert %{"accepted" => true, "operation" => "accepted"} =
             build_conn()
             |> post_batch(parent_batch)
             |> json_response(202)

    assert [["complete", 1, 2]] =
             Repo.query!(
               "SELECT status, chunk_count, expected_point_count FROM health_apple_quantity_series"
             ).rows
  end

  test "series state conflicts and resource bounds return stable HTTP statuses" do
    uuid = "11111111-1111-4111-8111-111111111111"
    parent = series_parent(uuid, 3)
    points = series_points(3)

    assert put_series_chunk(build_conn(), series_chunk(parent, 0, 0, points))
           |> json_response(201)

    changed_parent = Map.put(parent, "value", 73)

    assert %{"error" => "series_header_conflict"} =
             build_conn()
             |> put_series_chunk(series_chunk(changed_parent, 1, 0, [hd(points)]))
             |> json_response(409)

    assert %{"accepted" => true} =
             build_conn()
             |> post_batch(%{
               "schema_version" => 3,
               "batch_id" => "http-series-finalize",
               "records" => [parent]
             })
             |> json_response(202)

    assert %{"error" => "series_finalized"} =
             build_conn()
             |> put_series_chunk(series_chunk(parent, 1, 0, [hd(points)]))
             |> json_response(409)

    missing_uuid = "22222222-2222-4222-8222-222222222222"
    missing_parent = series_parent(missing_uuid, 2)

    assert %{"error" => "series_prefix_missing"} =
             build_conn()
             |> put_series_chunk(series_chunk(missing_parent, 1, 1, [List.last(points)]))
             |> json_response(409)

    assert %{"error" => "series_incomplete"} =
             build_conn()
             |> post_batch(%{
               "schema_version" => 3,
               "batch_id" => "http-series-incomplete",
               "records" => [missing_parent]
             })
             |> json_response(409)

    quota_uuid = "33333333-3333-4333-8333-333333333333"
    quota_parent = series_parent(quota_uuid, 2)

    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 1,
      series_bytes: 1_000_000,
      source_bytes: 1_000_000,
      source_series: 10
    })

    assert put_series_chunk(build_conn(), series_chunk(quota_parent, 0, 0, [hd(points)]))
           |> json_response(201)

    assert %{"error" => "series_too_large"} =
             build_conn()
             |> put_series_chunk(series_chunk(quota_parent, 1, 1, [List.last(points)]))
             |> json_response(413)

    Application.put_env(:mcp, :apple_health_series_staging_limits, %{
      series_chunks: 10,
      series_bytes: 1_000_000,
      source_bytes: 2_000_000,
      source_series: 1
    })

    capacity_parent =
      series_parent("44444444-4444-4444-8444-444444444444", 2)

    capacity_response =
      build_conn()
      |> put_series_chunk(series_chunk(capacity_parent, 0, 0, [hd(points)]))

    assert %{"error" => "series_source_capacity"} = json_response(capacity_response, 429)
    assert get_resp_header(capacity_response, "retry-after") == ["60"]
  end

  test "invalid contract fields are rejected with a bounded code", %{conn: conn} do
    response = post_batch(conn, Map.put(payload(), "future", %{"raw" => "secret"}))
    assert json_response(response, 400) == %{"error" => "invalid_apple_health_batch"}
    refute response.resp_body =~ "secret"
  end

  test "wire v2 and v3 are routed explicitly while v1 stays closed", %{
    conn: conn
  } do
    v2_quantity =
      payload()
      |> put_in(["records", Access.at(0), "series"], nil)

    assert %{"error" => "unknown_field"} =
             conn
             |> post_batch(v2_quantity)
             |> json_response(400)

    accepted_v2 =
      v2_quantity
      |> Map.put("schema_version", 2)
      |> Map.put("batch_id", "http-v2-batch")

    assert %{
             "accepted" => true,
             "status" => "accepted",
             "operation" => "accepted",
             "queue_state" => "queued",
             "object_revisions" => [
               %{"ordinal" => 0, "revision" => 1, "disposition" => "head"}
             ]
           } =
             build_conn()
             |> post_batch(accepted_v2)
             |> json_response(202)

    schema_3 =
      accepted_v2
      |> Map.put("schema_version", 3)
      |> Map.put("batch_id", "http-v3-batch")
      |> update_in(["records", Access.at(0)], &Map.delete(&1, "series"))

    assert %{"accepted" => true, "operation" => "accepted"} =
             build_conn()
             |> post_batch(schema_3)
             |> json_response(202)

    assert [[2]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
  end

  test "the scan-status side channel is bearer-gated, bounded, and idempotent", %{conn: conn} do
    assert %{"accepted" => true, "lanes" => [%{"disposition" => "recorded", "report_seq" => 1}]} =
             conn |> post_scan_status(scan_report()) |> json_response(200)

    assert %{"lanes" => [%{"disposition" => "duplicate", "report_seq" => 1}]} =
             build_conn() |> post_scan_status(scan_report()) |> json_response(200)

    # The report carries no health values and writes no ingest state.
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_ingest_batches").rows
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_observations").rows
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_intake_scan_reports").rows

    missing_installation =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/health/apple/scan-status", scan_report())

    assert %{"error" => "missing_installation_id"} = json_response(missing_installation, 400)

    unauthorized =
      build_conn()
      |> put_req_header("authorization", "Bearer wrong-token-wrong-token-wrong-tok")
      |> put_req_header("x-apple-health-installation-id", @installation_id)
      |> post("/health/apple/scan-status", scan_report())

    assert unauthorized.status in [401, 403]
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_intake_scan_reports").rows

    assert %{"error" => "unknown_scan_report_field"} =
             build_conn()
             |> post_scan_status(Map.put(scan_report(), "extra", true))
             |> json_response(400)
  end

  test "an oversized scan report is rejected before the body is parsed", %{conn: conn} do
    oversized = %{
      "schema_version" => 1,
      "reported_at" => "2026-08-01T09:00:00Z",
      "lanes" => [Map.put(scan_lane(), "lane", String.duplicate("x", 40_000))]
    }

    response = post_scan_status(conn, oversized)

    assert response.status in [400, 413]
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_intake_scan_reports").rows
  end

  defp scan_report do
    %{
      "schema_version" => 1,
      "reported_at" => "2026-08-01T09:00:00Z",
      "lanes" => [scan_lane()]
    }
  end

  defp scan_lane do
    %{
      "lane" => "v2.quantity.heart-rate",
      "scan_state" => "scanning",
      "baseline_available" => true,
      "discovered_record_count" => 12,
      "confirmed_record_count" => 4,
      "open_record_count" => 8,
      "resolved_without_confirmation_count" => 0,
      "catch_up_complete" => false
    }
  end

  defp post_scan_status(conn, body, installation_id \\ @installation_id) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-apple-health-installation-id", installation_id)
    |> post("/health/apple/scan-status", body)
  end

  defp post_batch(conn, body, installation_id \\ @installation_id) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-apple-health-installation-id", installation_id)
    |> post("/health/apple/batches", body)
  end

  defp put_series_chunk(conn, body, installation_id \\ @installation_id) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-apple-health-installation-id", installation_id)
    |> put("/health/apple/series/chunks", body)
  end

  defp series_chunk(parent, chunk_index, point_offset, points) do
    %{
      "schema_version" => 3,
      "chunk_index" => chunk_index,
      "point_offset" => point_offset,
      "parent" => parent,
      "points" => points
    }
  end

  defp series_parent(uuid, count) do
    payload()["records"]
    |> hd()
    |> Map.put("uuid", uuid)
    |> Map.put("count", count)
    |> Map.put("end_at", "2026-08-02T10:02:00+02:00")
    |> Map.put("series_ref", %{"protocol" => "chunked-v1"})
  end

  defp series_points(count) do
    Enum.map(0..(count - 1), fn index ->
      second = index |> Integer.to_string() |> String.pad_leading(2, "0")
      sampled_at = "2026-08-02T08:00:#{second}Z"
      %{"value" => 70 + index, "start_at" => sampled_at, "end_at" => sampled_at}
    end)
  end

  defp workout_payload(batch_id, base_revision, total_energy) do
    %{
      "schema_version" => 1,
      "batch_id" => batch_id,
      "records" => [
        %{
          "kind" => "workout",
          "uuid" => "22222222-2222-4222-8222-222222222222",
          "base_revision" => base_revision,
          "activity_type" => "HKWorkoutActivityTypeRunning",
          "start_at" => "2026-08-02T08:00:00+02:00",
          "end_at" => "2026-08-02T09:00:00+02:00",
          "source" => %{
            "bundle_id" => "com.apple.health",
            "version" => "26.0",
            "product_type" => "Watch9,1",
            "os_version" => "26.0"
          },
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
          "total_energy" => %{"value" => total_energy, "unit" => "kcal"},
          "total_distance" => %{"value" => 5_000.0, "unit" => "m"}
        }
      ]
    }
  end

  defp deletion_payload(batch_id, object_kind, uuid) do
    %{
      "schema_version" => 1,
      "batch_id" => batch_id,
      "records" => [
        %{"kind" => "deleted", "uuid" => uuid, "object_kind" => object_kind}
      ]
    }
  end

  defp payload do
    %{
      "schema_version" => 1,
      "batch_id" => "http-batch-1",
      "records" => [
        %{
          "kind" => "quantity",
          "uuid" => "11111111-1111-4111-8111-111111111111",
          "type" => "HKQuantityTypeIdentifierHeartRate",
          "value" => 72,
          "unit" => "count/min",
          "count" => 1,
          "start_at" => "2026-08-02T10:00:00+02:00",
          "end_at" => "2026-08-02T10:00:00+02:00",
          "source" => %{
            "bundle_id" => "com.apple.health",
            "version" => "26.0",
            "product_type" => "Watch9,1",
            "os_version" => "26.0"
          },
          "device" => %{
            "udi_device_identifier" => "01-example-watch-udi",
            "model" => "Apple Watch"
          },
          "metadata" => %{"time_zone" => "Europe/Berlin"}
        }
      ]
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
