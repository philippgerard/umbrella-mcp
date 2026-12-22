defmodule Mcp.Scalable.UpstreamTest do
  use ExUnit.Case, async: false

  alias Mcp.Scalable.Upstream

  @endpoint "https://mcp.scalable.capital/mcp"
  @token "test-scalable-access-token"

  setup do
    previous_requester = Application.get_env(:mcp, :scalable_mcp_requester)

    on_exit(fn -> restore_env(:scalable_mcp_requester, previous_requester) end)

    :ok
  end

  test "tool pagination stays inside one session and supports Streamable HTTP event responses" do
    test_pid = self()

    stub_requester(fn method, url, headers, body, timeout ->
      message = decode_body(body)
      send(test_pid, {:request, method, url, headers, message, timeout})

      case {method, message && message["method"], get_in(message || %{}, ["params", "cursor"])} do
        {:post, "initialize", nil} ->
          json_response(
            message["id"],
            %{
              "protocolVersion" => "2025-11-25",
              "capabilities" => %{},
              "serverInfo" => %{"name" => "Scalable", "version" => "1"}
            },
            [{"Mcp-Session-Id", "scalable-session"}]
          )

        {:post, "notifications/initialized", nil} ->
          {:ok, 202, [], ""}

        {:post, "tools/list", nil} ->
          json_response(message["id"], %{
            "tools" => [
              %{"name" => "get_account_profile", "inputSchema" => %{"type" => "object"}}
            ],
            "nextCursor" => "page-2"
          })

        {:post, "tools/list", "page-2"} ->
          sse_response(message["id"], %{
            "tools" => [
              %{"name" => "get_security_quote", "inputSchema" => %{"type" => "object"}}
            ]
          })

        {:delete, nil, nil} ->
          {:ok, 204, [], ""}
      end
    end)

    assert {:ok, tools} = Upstream.list_tools(@token, 2)
    assert Enum.map(tools, & &1["name"]) == ["get_account_profile", "get_security_quote"]

    assert_receive {:request, :post, @endpoint, initialize_headers, %{"method" => "initialize"},
                    initialize_timeout}

    assert initialize_headers["authorization"] == "Bearer " <> @token
    refute Map.has_key?(initialize_headers, "mcp-session-id")
    refute Map.has_key?(initialize_headers, "mcp-protocol-version")
    assert initialize_timeout in 1..20_000

    for expected_method <- ["notifications/initialized", "tools/list", "tools/list"] do
      assert_receive {:request, :post, @endpoint, headers, %{"method" => ^expected_method},
                      timeout}

      assert headers["authorization"] == "Bearer " <> @token
      assert headers["mcp-session-id"] == "scalable-session"
      assert headers["mcp-protocol-version"] == "2025-11-25"
      assert timeout in 1..20_000
    end

    assert_receive {:request, :delete, @endpoint, close_headers, nil, close_timeout}
    assert close_headers["mcp-session-id"] == "scalable-session"
    assert close_timeout in 1..1_000
  end

  test "redirects are rejected without forwarding the bearer or response details" do
    test_pid = self()
    private_detail = "private-account@example.test"

    stub_requester(fn method, url, headers, body, _timeout ->
      send(test_pid, {:request, method, url, headers, body})

      {:ok, 307, [{"location", "https://untrusted.example.test/steal"}], private_detail}
    end)

    assert {:error, message} = Upstream.list_tools(@token)
    refute message =~ @token
    refute message =~ private_detail
    refute message =~ "untrusted.example.test"

    assert_receive {:request, :post, @endpoint, %{"authorization" => "Bearer " <> @token}, _}
    refute_receive {:request, _, _, _, _}
  end

  test "a tool call uses the negotiated session and returns only its MCP result" do
    stub_requester(fn method, _url, _headers, body, _timeout ->
      message = decode_body(body)

      case {method, message && message["method"]} do
        {:post, "initialize"} ->
          json_response(
            message["id"],
            %{
              "protocolVersion" => "2025-11-25",
              "capabilities" => %{},
              "serverInfo" => %{"name" => "Scalable", "version" => "1"}
            },
            [{"mcp-session-id", "call-session"}]
          )

        {:post, "notifications/initialized"} ->
          {:ok, 202, [], ""}

        {:post, "tools/call"} ->
          assert message["params"] == %{
                   "name" => "get_security_quote",
                   "arguments" => %{"isin" => "DE000TEST123"}
                 }

          json_response(message["id"], %{
            "content" => [%{"type" => "text", "text" => "price available"}]
          })

        {:delete, nil} ->
          {:ok, 204, [], ""}
      end
    end)

    assert Upstream.call_tool(@token, "get_security_quote", %{"isin" => "DE000TEST123"}) ==
             {:ok, %{"content" => [%{"type" => "text", "text" => "price available"}]}}
  end

  defp stub_requester(fun), do: Application.put_env(:mcp, :scalable_mcp_requester, fun)

  defp json_response(id, result, extra_headers \\ []) do
    {:ok, 200, [{"content-type", "application/json; charset=utf-8"} | extra_headers],
     Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})}
  end

  defp sse_response(id, result) do
    data = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
    {:ok, 200, [{"content-type", "text/event-stream"}], "event: message\ndata: #{data}\n\n"}
  end

  defp decode_body(nil), do: nil
  defp decode_body(body), do: Jason.decode!(body)

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
