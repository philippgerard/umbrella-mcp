defmodule McpWeb.McpExtensionsTest do
  use McpWeb.ConnCase, async: false

  alias Mcp.Auth.ServiceTokens
  alias Mcp.Insights.ScanRequests

  @version "2026-07-28"
  @skills "io.modelcontextprotocol/skills"
  @tasks "io.modelcontextprotocol/tasks"
  @task_caps %{"extensions" => %{@tasks => %{}}}
  @scan_scopes ["insights:read", "insights:write"]
  @scan "insights_discover_patterns"

  setup do
    for repo <- [Mcp.Repos.Audit, Mcp.Repos.Insights] do
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    end

    :ok
  end

  test "stateless discovery, direct lookup and resource discovery expose one verifiable guide" do
    %{id: id, token: token} = service_token("skill-reader", ["diagnostics:read"])

    assert %{"skills" => [entry], "cacheScope" => "private"} =
             result(request(token, "skills/list"))

    assert %{last_used_at: last_used} = Mcp.Repos.Auth.get!(Mcp.Auth.ServiceToken, id)
    assert is_integer(last_used)

    assert %{"capabilities" => %{"extensions" => extensions, "resources" => %{}}} =
             result(request(token, "server/discover"))

    assert extensions[@skills] == %{}
    assert extensions[@tasks] == %{}

    assert %{"uri" => uri, "resources" => [%{"uri" => uri, "digest" => digest, "size" => size}]} =
             entry

    assert %{"skill" => ^entry} = result(request(token, "skills/get", %{"uri" => uri}))
    assert %{"resources" => [%{"uri" => ^uri}]} = result(request(token, "resources/list"))
    read = %{"uri" => uri}

    assert %{"contents" => [%{"text" => text, "mimeType" => "text/markdown"}]} =
             result(request(token, "resources/read", read))

    assert byte_size(text) == size
    assert "sha256:" <> Base.encode16(:crypto.hash(:sha256, text), case: :lower) == digest

    assert {:ok, _} = ServiceTokens.set_scopes(id, ["time:read"])
    assert %{"skills" => []} = result(request(token, "skills/list"))
    assert %{"resources" => []} = result(request(token, "resources/list"))

    for method <- ["skills/get", "resources/read"] do
      assert %{"code" => -32_602} = error(request(token, method, read))
    end
  end

  test "extension dispatch rechecks a bearer narrowed or revoked since pre-body admission" do
    %{id: id, token: token} = service_token("changed-while-reading", ["diagnostics:read"])

    body = %{
      "jsonrpc" => "2.0",
      "method" => "skills/list",
      "id" => 1,
      "params" => %{
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => @version,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    conn =
      build_conn(:post, "/mcp", body)
      |> put_req_header("accept", "application/json")
      |> put_req_header("mcp-protocol-version", @version)
      |> put_req_header("mcp-method", "skills/list")
      |> put_req_header("authorization", "Bearer " <> token)
      |> McpWeb.RequireMcpAuth.call([])

    assert conn.assigns.mcp_auth.scope == "diagnostics:read"
    assert {:ok, _} = ServiceTokens.set_scopes(id, ["time:read"])
    assert %{"skills" => []} = result(McpWeb.Plugs.McpExtensions.call(conn, []))
    assert :ok = ServiceTokens.revoke(id)
    assert McpWeb.Plugs.McpExtensions.call(conn, []).status == 401
  end

  test "unparsed media types are rejected before either transport can decode a POST body" do
    %{token: token} = service_token("media-type", ["time:read"])

    conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "text/plain")
      |> post("/mcp", "{}")

    assert conn.status == 415
  end

  test "skill requests enforce the SDK's optional client metadata types" do
    %{token: token} = service_token("metadata", ["diagnostics:read"])
    headers = [{"mcp-protocol-version", @version}, {"mcp-method", "skills/list"}]

    for malformed <- [
          %{"io.modelcontextprotocol/clientInfo" => "x"},
          %{"io.modelcontextprotocol/logLevel" => 5}
        ] do
      meta =
        Map.merge(
          %{
            "io.modelcontextprotocol/protocolVersion" => @version,
            "io.modelcontextprotocol/clientCapabilities" => %{}
          },
          malformed
        )

      conn = post_rpc(token, "skills/list", %{"_meta" => meta}, headers)
      assert conn.status == 400
      assert %{"code" => -32_602} = error(conn)
    end
  end

  test "all extension paths require valid credentials and matched HTTP mirrors" do
    %{token: token} = service_token("transport-check", @scan_scopes)

    for method <- [
          "skills/list",
          "skills/get",
          "resources/read",
          "tasks/get",
          "tasks/cancel",
          "tasks/update"
        ] do
      assert request("invalid", method, %{"uri" => "skill://example/SKILL.md"}, @task_caps).status ==
               401
    end

    for {method, mirror} <- [{"skills/list", "skills/get"}, {"tasks/get", "tasks/cancel"}] do
      conn = request(token, method, %{}, @task_caps, [{"mcp-method", mirror}])
      assert conn.status == 400
      assert %{"code" => -32_020} = error(conn)
    end

    uri = "skill://umbrella-provider-diagnostics/SKILL.md"
    conn = request(token, "resources/read", %{"uri" => uri}, %{}, [{"mcp-name", "unrelated"}])
    assert conn.status == 400
    assert %{"code" => -32_020} = error(conn)
  end

  test "the portable workflow retrieves retained failure evidence using ordinary tool calls" do
    %{token: token} = service_token("diagnostic-reader", ["diagnostics:read"])

    assert {:ok, failure} =
             Mcp.SyncFailures.record(%{
               mcp: "health",
               source_id: "whoop",
               resource: "cycles_workouts",
               outcome: "partial",
               occurred_at: System.system_time(:millisecond) - :timer.hours(48),
               summary: "cycle sync partially completed",
               errors: [
                 %{
                   phase: "sync",
                   component: "cycles",
                   http_status: 503,
                   response_body: "private fixture"
                 }
               ]
             })

    source = %{"mcp" => "health", "source_id" => "whoop"}

    assert %{"latest_failure" => latest} =
             tool_json(token, "diagnostics_get_source_snapshot", source)

    assert latest["id"] == failure.id
    assert latest["occurred_at_unix_ms"] == failure.occurred_at
    assert %{"failures" => [listed]} = tool_json(token, "diagnostics_list_sync_failures", source)
    assert listed["id"] == failure.id
    detail = tool_json(token, "diagnostics_get_sync_failure", %{"id" => listed["id"]})
    assert [%{"component" => "cycles", "http_status" => 503}] = detail["errors"]
    refute inspect(detail) =~ "private fixture"
  end

  test "session clients get the original receipt and can poll without extensions" do
    %{token: token} = service_token("legacy-scanner", @scan_scopes)

    init =
      post_rpc(
        token,
        "initialize",
        %{
          "protocolVersion" => "2025-11-25",
          "clientInfo" => %{"name" => "plain-tools", "version" => "1"},
          "capabilities" => %{}
        },
        []
      )

    assert %{"capabilities" => capabilities} = result(init)
    refute Map.has_key?(capabilities, "extensions")
    [session] = get_resp_header(init, "mcp-session-id")
    headers = [{"mcp-session-id", session}, {"mcp-protocol-version", "2025-11-25"}]

    assert post_message(
             token,
             %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
             headers
           ).status == 202

    receipt =
      token |> post_rpc("tools/call", %{"name" => @scan, "arguments" => %{}}, headers) |> result()

    assert %{"accepted" => true, "scan_id" => scan_id} = tool_payload(receipt)
    poll = %{"name" => "insights_get_pattern_scan", "arguments" => %{"scan_id" => scan_id}}

    assert %{"scan_id" => ^scan_id, "state" => "queued"} =
             token |> post_rpc("tools/call", poll, headers) |> result() |> tool_payload()
  end

  test "Todo sync queues through the write scope and the receipt stays connection-bound" do
    %{token: reader} = service_token("todo-reader", ["todo:read"])
    %{token: writer} = service_token("todo-writer", ["todo:read", "todo:write"])
    %{token: other} = service_token("todo-writer", ["todo:read", "todo:write"])

    call = %{"name" => "todo_sync", "arguments" => %{}}
    assert inspect(decode(request(reader, "tools/call", call))) =~ "insufficient_scope"

    assert %{"status" => "accepted", "job_id" => job_id, "poll_with" => "todo_status"} =
             tool_json(writer, "todo_sync", %{})

    assert %{"status" => "queued", "job_id" => ^job_id} =
             tool_json(writer, "todo_status", %{"job_id" => job_id})

    poll = %{"name" => "todo_status", "arguments" => %{"job_id" => job_id}}
    assert %{"isError" => true} = result(request(other, "tools/call", poll))
  end

  test "stateless callers opt into task handles per request over the same durable scan" do
    %{id: id, token: token} = service_token("shared-name", @scan_scopes)
    %{token: other} = service_token("shared-name", @scan_scopes)

    assert %{"accepted" => true, "scan_id" => scan_id} = tool_json(token, @scan, %{})

    assert %{"resultType" => "task", "taskId" => task_id, "status" => "working"} =
             result(
               request(token, "tools/call", %{"name" => @scan, "arguments" => %{}}, @task_caps)
             )

    task = %{"taskId" => task_id}
    unsupported = request(token, "tasks/get", task)
    assert unsupported.status == 400

    assert %{"code" => -32_021, "data" => %{"requiredCapabilities" => @task_caps}} =
             error(unsupported)

    assert %{"resultType" => "complete", "status" => "working", "taskId" => ^task_id} =
             result(request(token, "tasks/get", task, @task_caps))

    for method <- ["tasks/get", "tasks/cancel"] do
      assert %{"code" => -32_602} = error(request(other, method, task, @task_caps))
    end

    assert {:ok, _} = ServiceTokens.set_scopes(id, ["insights:write"])
    assert %{"code" => -32_602} = error(request(token, "tasks/get", task, @task_caps))
    assert {:ok, _} = ServiceTokens.set_scopes(id, @scan_scopes)
    # Deliver the terminal worker state without calling any upstream service.
    scan = ScanRequests.get(scan_id)
    assert {:ok, _} = ScanRequests.finish(scan["id"], "completed", nil)

    assert %{"status" => "completed", "result" => tool_result} =
             result(request(token, "tasks/get", task, @task_caps))

    assert %{"state" => "completed", "scan_id" => ^scan_id} = tool_payload(tool_result)
  end

  defp service_token(name, scopes) do
    {:ok, created} = ServiceTokens.create(name, scopes)
    created
  end

  defp request(token, method, params \\ %{}, caps \\ %{}, headers \\ []) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => caps,
      "io.modelcontextprotocol/clientInfo" => %{"name" => "extension-test", "version" => "1"}
    }

    mirrors =
      case method do
        "tools/call" -> [{"mcp-name", params["name"]}]
        "resources/read" -> [{"mcp-name", params["uri"]}]
        _ -> []
      end

    post_rpc(
      token,
      method,
      Map.put(params, "_meta", meta),
      [{"mcp-protocol-version", @version}, {"mcp-method", method}] ++ mirrors ++ headers
    )
  end

  defp post_rpc(token, method, params, headers) do
    post_message(
      token,
      %{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => method,
        "params" => params
      },
      headers
    )
  end

  defp post_message(token, message, headers) do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn = Enum.reduce(headers, conn, fn {key, value}, acc -> put_req_header(acc, key, value) end)

    post(conn, "/mcp", Jason.encode!(message))
  end

  defp tool_json(token, name, args) do
    request(token, "tools/call", %{"name" => name, "arguments" => args})
    |> result()
    |> tool_payload()
  end

  defp tool_payload(%{"content" => [%{"type" => "text", "text" => json}]}),
    do: Jason.decode!(json)

  defp result(conn), do: Map.fetch!(decode(conn), "result")
  defp error(conn), do: Map.fetch!(decode(conn), "error")

  defp decode(conn) do
    case get_resp_header(conn, "content-type") do
      ["text/event-stream" <> _] ->
        conn.resp_body
        |> String.split("\n")
        |> Enum.find_value(fn
          "data: " <> json -> Jason.decode!(json)
          _ -> nil
        end)

      _ ->
        Jason.decode!(conn.resp_body)
    end
  end
end
