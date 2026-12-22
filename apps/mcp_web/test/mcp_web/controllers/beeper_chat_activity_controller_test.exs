defmodule McpWeb.BeeperChatActivityControllerTest do
  use McpWeb.ConnCase, async: false

  alias Mcp.Repos.Crm, as: Repo

  @token String.duplicate("b", 32)
  @installation "bridge-installation-alpha"
  @writer_grant String.duplicate("writer_grant_a", 3)
  @other_writer_grant String.duplicate("writer_grant_b", 3)

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Application.get_env(:mcp, :beeper_ingest_token)
    previous_storage_limits = Application.get_env(:mcp, :crm_chat_storage_limits)
    previous_vault = Application.get_env(:mcp, Mcp.Vault)
    previous_rate_limit_enabled = Application.get_env(:mcp, :rate_limit_enabled)
    Application.put_env(:mcp, :beeper_ingest_token, @token)

    on_exit(fn ->
      stop_owner(owner)
      restore_env(:crm_chat_storage_limits, previous_storage_limits)
      restore_env(Mcp.Vault, previous_vault)
      restore_env(:rate_limit_enabled, previous_rate_limit_enabled)

      if previous do
        Application.put_env(:mcp, :beeper_ingest_token, previous)
      else
        Application.delete_env(:mcp, :beeper_ingest_token)
      end
    end)

    {:ok, crm_owner: owner}
  end

  test "preflight returns the contract and lane sequence without persisting or echoing identifiers",
       %{conn: conn} do
    response = post_preflight(conn, preflight_payload())

    assert json_response(response, 200) == %{
             "schema_version" => 1,
             "source" => "beeper",
             "timezone" => "Europe/Berlin",
             "expected_sequence" => 1,
             "limits" => %{
               "max_batch_bytes" => 512_000,
               "max_identities" => 200,
               "max_activity_days" => 500,
               "max_daily_count" => 100_000,
               "max_coverage_days" => 7_305
             }
           }

    refute response.resp_body =~ @installation
    refute response.resp_body =~ "beeper-account-primary"
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]

    assert post_batch(build_conn(), payload()) |> json_response(201)

    source_before = Repo.query!("SELECT * FROM crm_chat_source_instances").rows
    receipts_before = Repo.query!("SELECT * FROM crm_chat_ingest_batches").rows

    [[installation_hash, account_hash]] =
      Repo.query!("SELECT installation_hash, account_hash FROM crm_chat_source_instances").rows

    known_lane = post_preflight(build_conn(), preflight_payload())
    assert %{"expected_sequence" => 2} = json_response(known_lane, 200)

    refute known_lane.resp_body =~ @installation
    refute known_lane.resp_body =~ "beeper-account-primary"
    refute known_lane.resp_body =~ installation_hash
    refute known_lane.resp_body =~ account_hash

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[1]]
    assert Repo.query!("SELECT * FROM crm_chat_source_instances").rows == source_before
    assert Repo.query!("SELECT * FROM crm_chat_ingest_batches").rows == receipts_before
  end

  test "preflight rejects unknown content-shaped fields and missing installation lineage", %{
    conn: conn
  } do
    canary = "CANARY-MESSAGE-CONTENT-DO-NOT-ECHO"

    response = post_preflight(conn, Map.put(preflight_payload(), "text", canary))
    assert json_response(response, 400)["error"] == "unknown_field"
    refute response.resp_body =~ canary

    missing_header =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/crm/chat-activity/preflight", preflight_payload())

    assert json_response(missing_header, 400)["error"] == "missing_installation_id"

    duplicate_header =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> prepend_req_headers([
        {"x-beeper-installation-id", @installation},
        {"x-beeper-installation-id", "bridge-installation-beta"}
      ])
      |> post("/crm/chat-activity/preflight", preflight_payload())

    assert json_response(duplicate_header, 400)["error"] == "missing_installation_id"
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]
  end

  test "preflight returns 503 when the HMAC key is unavailable", %{conn: conn} do
    Application.put_env(:mcp, Mcp.Vault, key: "not-32-bytes")

    assert post_preflight(conn, preflight_payload()) |> json_response(503) == %{
             "error" => "identity_key_unavailable"
           }
  end

  test "preflight returns 503 when CRM storage is unavailable", %{
    conn: conn,
    crm_owner: owner
  } do
    Ecto.Adapters.SQL.Sandbox.stop_owner(owner)

    assert post_preflight(conn, preflight_payload()) |> json_response(503) == %{
             "error" => "storage_error"
           }
  end

  test "accepts a bounded batch, echoes no provider identity, and replays safely", %{conn: conn} do
    accepted = post_batch(conn, payload())

    assert %{
             "accepted" => true,
             "receipt_id" => receipt_id,
             "operation" => "accepted",
             "sequence" => 1,
             "identity_count" => 1,
             "activity_day_count" => 1
           } = json_response(accepted, 201)

    refute accepted.resp_body =~ @installation
    refute accepted.resp_body =~ "beeper-account-primary"
    refute accepted.resp_body =~ "telegram-peer-1"
    refute accepted.resp_body =~ "Alice Example"

    replay = post_batch(build_conn(), payload())

    assert %{"receipt_id" => ^receipt_id, "operation" => "duplicate"} =
             json_response(replay, 200)

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[1]]
  end

  test "unclaimed legacy mode accepts only headerless new batches but still acknowledges duplicates" do
    assert post_fenced_batch(build_conn(), payload(), 1, @writer_grant)
           |> json_response(409) == %{"error" => "writer_superseded"}

    partial_fence =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> put_req_header("x-beeper-installation-id", @installation)
      |> put_req_header("x-beeper-writer-epoch", "1")
      |> post("/crm/chat-activity/batches", payload())

    assert json_response(partial_fence, 400) == %{"error" => "invalid_writer_fence"}
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]

    accepted = post_batch(build_conn(), payload())
    assert %{"receipt_id" => receipt_id, "operation" => "accepted"} = json_response(accepted, 201)

    duplicate_with_partial_fence =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> put_req_header("x-beeper-installation-id", @installation)
      |> put_req_header("x-beeper-writer-epoch", "1")
      |> post("/crm/chat-activity/batches", payload())

    assert %{"receipt_id" => ^receipt_id, "operation" => "duplicate"} =
             json_response(duplicate_with_partial_fence, 200)

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
  end

  test "writer lease elects one installation and fences HTTP batches without losing duplicates" do
    active = post_writer_lease(build_conn(), lease_payload("acquire", @writer_grant))

    assert %{
             "schema_version" => 1,
             "source" => "beeper",
             "status" => "active",
             "epoch" => 1,
             "renew_after_seconds" => 75,
             "lease_expires_at" => lease_expires_at,
             "server_time" => server_time
           } = json_response(active, 200)

    assert {:ok, _lease_expiry, 0} = DateTime.from_iso8601(lease_expires_at)
    assert {:ok, _server_now, 0} = DateTime.from_iso8601(server_time)
    refute active.resp_body =~ @installation
    refute active.resp_body =~ @writer_grant

    standby =
      post_writer_lease(
        build_conn(),
        lease_payload("acquire", @other_writer_grant),
        "bridge-installation-beta"
      )

    assert %{"status" => "standby", "epoch" => 1} = json_response(standby, 200)
    refute standby.resp_body =~ "bridge-installation-beta"
    refute standby.resp_body =~ @other_writer_grant

    assert post_batch(build_conn(), payload()) |> json_response(409) == %{
             "error" => "writer_fence_required"
           }

    malformed =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> put_req_header("x-beeper-installation-id", @installation)
      |> put_req_header("x-beeper-writer-epoch", "1")
      |> post("/crm/chat-activity/batches", payload())

    assert json_response(malformed, 400) == %{"error" => "invalid_writer_fence"}

    accepted = post_fenced_batch(build_conn(), payload(), 1, @writer_grant)

    assert %{"operation" => "accepted", "receipt_id" => receipt_id} =
             json_response(accepted, 201)

    duplicate_without_fence = post_batch(build_conn(), payload())

    assert %{"operation" => "duplicate", "receipt_id" => ^receipt_id} =
             json_response(duplicate_without_fence, 200)

    duplicate_headers =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> put_req_header("x-beeper-installation-id", @installation)
      |> prepend_req_headers([
        {"x-beeper-writer-epoch", "1"},
        {"x-beeper-writer-epoch", "2"},
        {"x-beeper-writer-grant", @writer_grant}
      ])
      |> post("/crm/chat-activity/batches", payload())

    assert %{"operation" => "duplicate", "receipt_id" => ^receipt_id} =
             json_response(duplicate_headers, 200)

    nonduplicate =
      payload()
      |> Map.put("batch_id", "batch-2")
      |> Map.put("sequence", 2)

    duplicate_fence_headers =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> put_req_header("x-beeper-installation-id", @installation)
      |> prepend_req_headers([
        {"x-beeper-writer-epoch", "1"},
        {"x-beeper-writer-epoch", "2"},
        {"x-beeper-writer-grant", @writer_grant}
      ])
      |> post("/crm/chat-activity/batches", nonduplicate)

    assert json_response(duplicate_fence_headers, 400) == %{
             "error" => "invalid_writer_fence"
           }

    released =
      post_writer_lease(build_conn(), lease_payload("release", @writer_grant, 1))

    assert %{"status" => "released", "epoch" => 1, "renew_after_seconds" => 0} =
             json_response(released, 200)

    takeover =
      post_writer_lease(
        build_conn(),
        lease_payload("acquire", @other_writer_grant),
        "bridge-installation-beta"
      )

    assert %{"status" => "active", "epoch" => 2} = json_response(takeover, 200)

    assert post_fenced_batch(build_conn(), nonduplicate, 1, @writer_grant)
           |> json_response(409) == %{"error" => "writer_superseded"}

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
  end

  test "same batch identity with changed metadata returns 409", %{conn: conn} do
    assert post_batch(conn, payload()) |> json_response(201)
    changed = put_in(payload(), ["activity_days", Access.at(0), "outbound_count"], 9)

    assert json_response(post_batch(build_conn(), changed), 409)["error"] ==
             "idempotency_conflict"

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
  end

  test "a cumulative storage ceiling returns 507 and commits no partial lane", %{conn: conn} do
    Application.put_env(:mcp, :crm_chat_storage_limits, %{
      source_instances_global: 1,
      source_instances_per_account: 1
    })

    assert post_batch(conn, payload()) |> json_response(201)

    second =
      payload()
      |> Map.put("account_id", "beeper-account-secondary")
      |> Map.put("batch_id", "batch-secondary-1")

    response = post_batch(build_conn(), second, "bridge-installation-secondary")
    assert json_response(response, 507)["error"] == "source_capacity"
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[1]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
  end

  test "installation lineage is header-only and cannot be supplied in JSON", %{conn: conn} do
    response =
      conn
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/crm/chat-activity/batches", Map.put(payload(), "installation_id", @installation))

    assert json_response(response, 400)["error"] == "missing_installation_id"
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
  end

  test "content-shaped fields are rejected and the canary never appears in storage or response",
       %{
         conn: conn
       } do
    canary = "CANARY-MESSAGE-CONTENT-DO-NOT-STORE"
    response = post_batch(conn, Map.put(payload(), "text", canary))
    assert json_response(response, 400)["error"] == "unknown_field"
    refute response.resp_body =~ canary

    stored =
      [
        Repo.query!("SELECT * FROM crm_chat_source_instances").rows,
        Repo.query!("SELECT * FROM crm_external_identities").rows,
        Repo.query!("SELECT * FROM crm_chat_activity_days").rows,
        Repo.query!("SELECT * FROM crm_chat_ingest_batches").rows
      ]
      |> inspect()

    refute stored =~ canary
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
  end

  test "unset and bad credentials fail before malformed JSON is parsed" do
    Application.delete_env(:mcp, :beeper_ingest_token)

    for path <- [
          "/crm/chat-activity/batches",
          "/crm/chat-activity/preflight",
          "/crm/chat-activity/writer-lease"
        ] do
      unavailable =
        build_conn(:post, path, "{")
        |> put_req_header("content-type", "application/json")
        |> McpWeb.Endpoint.call([])

      assert unavailable.status == 503
    end

    Application.put_env(:mcp, :beeper_ingest_token, @token)

    for path <- [
          "/crm/chat-activity/batches",
          "/crm/chat-activity/preflight",
          "/crm/chat-activity/writer-lease"
        ] do
      unauthorized =
        build_conn(:post, path, "{")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer wrong-token")
        |> McpWeb.Endpoint.call([])

      assert unauthorized.status == 401
    end
  end

  test "the route-specific parser rejects oversized bodies even without content-length" do
    body = Jason.encode!(%{"padding" => String.duplicate("x", 512_100)})

    error =
      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        build_conn(:post, "/crm/chat-activity/batches", body)
        |> delete_req_header("content-length")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer #{@token}")
        |> put_req_header("x-beeper-installation-id", @installation)
        |> McpWeb.Endpoint.call([])
      end

    assert Plug.Exception.status(error) == 413

    preflight_body = Jason.encode!(%{"padding" => String.duplicate("x", 4_100)})

    preflight_error =
      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        build_conn(:post, "/crm/chat-activity/preflight", preflight_body)
        |> delete_req_header("content-length")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer #{@token}")
        |> put_req_header("x-beeper-installation-id", @installation)
        |> McpWeb.Endpoint.call([])
      end

    assert Plug.Exception.status(preflight_error) == 413

    writer_lease_body = Jason.encode!(%{"padding" => String.duplicate("x", 4_100)})

    writer_lease_error =
      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        build_conn(:post, "/crm/chat-activity/writer-lease", writer_lease_body)
        |> delete_req_header("content-length")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer #{@token}")
        |> put_req_header("x-beeper-installation-id", @installation)
        |> McpWeb.Endpoint.call([])
      end

    assert Plug.Exception.status(writer_lease_error) == 413
  end

  test "alternate methods are rejected before any JSON body parsing" do
    for path <- [
          "/crm/chat-activity/batches",
          "/crm/chat-activity/preflight",
          "/crm/chat-activity/writer-lease"
        ],
        method <- [:put, :patch, :delete] do
      response =
        build_conn(method, path, "{")
        |> put_req_header("content-type", "application/json")
        |> McpWeb.Endpoint.call([])

      assert response.status == 405
      assert response.resp_body =~ "method not allowed"
    end
  end

  test "preflight budget covers maximum recovery and remains independent from batch intake" do
    Application.put_env(:mcp, :rate_limit_enabled, true)
    remote_ip = {127, 0, 0, 201}

    # A destination-recovery run may preflight each of 32 supported account
    # lanes once during recovery and once again during synchronization.
    for _ <- 1..64 do
      response =
        build_conn(:post, "/crm/chat-activity/preflight", "{}")
        |> Map.put(:remote_ip, remote_ip)
        |> McpWeb.Plugs.PreBodyGate.call([])

      assert response.status == 401
      assert response.halted
    end

    limited =
      build_conn(:post, "/crm/chat-activity/preflight", "{}")
      |> Map.put(:remote_ip, remote_ip)
      |> McpWeb.Plugs.PreBodyGate.call([])

    assert limited.status == 429
    assert [_retry_after] = get_resp_header(limited, "retry-after")

    batch =
      build_conn(:post, "/crm/chat-activity/batches", "{}")
      |> Map.put(:remote_ip, remote_ip)
      |> put_req_header("authorization", "Bearer #{@token}")
      |> McpWeb.Plugs.PreBodyGate.call([])

    refute batch.halted
    assert :beeper_chat_ingest in batch.private.mcp_pre_body_rate_limits
    refute :beeper_chat_preflight in batch.private.mcp_pre_body_rate_limits
  end

  test "writer lease heartbeat has an independent pre-body request budget" do
    Application.put_env(:mcp, :rate_limit_enabled, true)
    remote_ip = {127, 0, 0, 202}

    for _ <- 1..30 do
      response =
        build_conn(:post, "/crm/chat-activity/writer-lease", "{}")
        |> Map.put(:remote_ip, remote_ip)
        |> McpWeb.Plugs.PreBodyGate.call([])

      assert response.status == 401
      assert response.halted
    end

    limited =
      build_conn(:post, "/crm/chat-activity/writer-lease", "{}")
      |> Map.put(:remote_ip, remote_ip)
      |> McpWeb.Plugs.PreBodyGate.call([])

    assert limited.status == 429

    batch =
      build_conn(:post, "/crm/chat-activity/batches", "{}")
      |> Map.put(:remote_ip, remote_ip)
      |> put_req_header("authorization", "Bearer #{@token}")
      |> McpWeb.Plugs.PreBodyGate.call([])

    refute batch.halted
    assert :beeper_chat_ingest in batch.private.mcp_pre_body_rate_limits
    refute :beeper_chat_writer_lease in batch.private.mcp_pre_body_rate_limits
  end

  defp post_batch(conn, body, installation \\ @installation) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-beeper-installation-id", installation)
    |> post("/crm/chat-activity/batches", body)
  end

  defp post_preflight(conn, body, installation \\ @installation) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-beeper-installation-id", installation)
    |> post("/crm/chat-activity/preflight", body)
  end

  defp post_writer_lease(conn, body, installation \\ @installation) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-beeper-installation-id", installation)
    |> post("/crm/chat-activity/writer-lease", body)
  end

  defp post_fenced_batch(conn, body, epoch, grant_id, installation \\ @installation) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("x-beeper-installation-id", installation)
    |> put_req_header("x-beeper-writer-epoch", to_string(epoch))
    |> put_req_header("x-beeper-writer-grant", grant_id)
    |> post("/crm/chat-activity/batches", body)
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)

  defp stop_owner(owner) do
    Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
  catch
    :exit, _reason -> :ok
  end

  defp payload do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "account_id" => "beeper-account-primary",
      "batch_id" => "batch-1",
      "sequence" => 1,
      "timezone" => "Europe/Berlin",
      "coverage" => %{
        "from_utc" => "2026-08-08T08:00:00Z",
        "to_utc" => "2026-08-08T12:00:00Z",
        "complete" => false
      },
      "identities" => [
        %{
          "network" => "telegram",
          "peer_id" => "telegram-peer-1",
          "display_name" => "Alice Example",
          "username" => "alice_example"
        }
      ],
      "activity_days" => [
        %{
          "network" => "telegram",
          "peer_id" => "telegram-peer-1",
          "chat_type" => "direct",
          "local_date" => "2026-08-08",
          "first_at_utc" => "2026-08-08T08:15:00Z",
          "last_at_utc" => "2026-08-08T11:45:00Z",
          "inbound_count" => 2,
          "outbound_count" => 1
        }
      ]
    }
  end

  defp preflight_payload do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "account_id" => "beeper-account-primary"
    }
  end

  defp lease_payload(operation, grant_id, epoch \\ nil) do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "operation" => operation,
      "grant_id" => grant_id
    }
    |> then(fn request -> if epoch, do: Map.put(request, "epoch", epoch), else: request end)
  end
end
