defmodule Mcp.Scalable.Upstream do
  @moduledoc false

  @endpoint "https://mcp.scalable.capital/mcp"
  @timeout_ms 20_000
  @operation_timeout_ms 60_000
  @cleanup_timeout_ms 1_000
  @max_response_bytes 10 * 1024 * 1024

  @doc false
  def list_tools(access_token, max_pages \\ 20)

  def list_tools(access_token, max_pages)
      when is_binary(access_token) and access_token != "" and is_integer(max_pages) and
             max_pages > 0 do
    with_session(access_token, fn session ->
      collect_tool_pages(access_token, session, nil, [], 0, max_pages)
    end)
  end

  def list_tools(_access_token, _max_pages),
    do: {:error, "Scalable MCP request could not be started"}

  @doc false
  def call_tool(access_token, tool, arguments)
      when is_binary(access_token) and access_token != "" and is_binary(tool) and
             is_map(arguments) do
    with_session(access_token, fn session ->
      case rpc(access_token, session, "tools/call", %{
             "name" => tool,
             "arguments" => arguments
           }) do
        {:ok, %{"isError" => true}, _headers} ->
          {:error, "Scalable MCP rejected the request"}

        {:ok, %{} = result, _headers} ->
          {:ok, result}

        {:ok, _result, _headers} ->
          {:error, "Scalable MCP returned an unexpected response"}

        {:error, _reason} = error ->
          error
      end
    end)
  end

  def call_tool(_access_token, _tool, _arguments),
    do: {:error, "Scalable MCP request could not be started"}

  defp with_session(access_token, operation) do
    case initialize(access_token) do
      {:ok, session} ->
        try do
          operation.(session)
        rescue
          _ -> {:error, "Scalable MCP request failed"}
        catch
          :exit, _ -> {:error, "Scalable MCP request failed"}
        after
          close_session(access_token, session)
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp initialize(access_token) do
    proposed_version = Anubis.Protocol.latest_version()

    initial_session = %{
      id: nil,
      protocol_version: nil,
      deadline_ms: monotonic_ms() + @operation_timeout_ms
    }

    params = %{
      "protocolVersion" => proposed_version,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "mcp_umbrella", "version" => "1.0.0"}
    }

    case rpc(access_token, initial_session, "initialize", params) do
      {:ok, %{"protocolVersion" => version}, response_headers}
      when is_binary(version) and version != "" ->
        case Anubis.Protocol.validate_version(version) do
          :ok ->
            session = %{
              id: response_header(response_headers, "mcp-session-id"),
              protocol_version: version,
              deadline_ms: initial_session.deadline_ms
            }

            case notification(access_token, session, "notifications/initialized", %{}) do
              :ok ->
                {:ok, session}

              {:error, _reason} = error ->
                close_session(access_token, session)
                error
            end

          {:error, _reason} ->
            {:error, "Scalable MCP selected an unsupported protocol version"}
        end

      {:ok, _result, _headers} ->
        {:error, "Scalable MCP initialization returned an unexpected response"}

      {:error, _reason} ->
        {:error, "Scalable MCP initialization failed"}
    end
  end

  defp collect_tool_pages(_access_token, _session, _cursor, _pages, page, max_pages)
       when page >= max_pages,
       do: {:error, "Scalable tools/list exceeded the pagination limit"}

  defp collect_tool_pages(access_token, session, cursor, pages, page, max_pages) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    case rpc(access_token, session, "tools/list", params) do
      {:ok, %{"tools" => tools} = result, _headers} when is_list(tools) ->
        next_cursor = result["nextCursor"]

        cond do
          not Enum.all?(tools, &is_map/1) ->
            {:error, "Scalable tools/list returned an unexpected payload"}

          is_binary(next_cursor) and next_cursor != "" ->
            collect_tool_pages(
              access_token,
              session,
              next_cursor,
              [tools | pages],
              page + 1,
              max_pages
            )

          next_cursor in [nil, ""] ->
            {:ok, [tools | pages] |> Enum.reverse() |> Enum.concat()}

          true ->
            {:error, "Scalable tools/list returned an unexpected payload"}
        end

      {:ok, _result, _headers} ->
        {:error, "Scalable tools/list returned an unexpected payload"}

      {:error, _reason} = error ->
        error
    end
  end

  defp rpc(access_token, session, method, params) do
    id = System.unique_integer([:positive, :monotonic])

    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

    with {:ok, status, response_headers, response_body} <-
           request(:post, access_token, session, body),
         true <- status in 200..299,
         {:ok, messages} <- decode_messages(response_headers, response_body),
         %{} = response <- Enum.find(messages, &(&1["id"] == id)) do
      cond do
        Map.has_key?(response, "result") ->
          {:ok, response["result"], response_headers}

        Map.has_key?(response, "error") ->
          {:error, "Scalable MCP rejected the request"}

        true ->
          {:error, "Scalable MCP returned an unexpected response"}
      end
    else
      false -> {:error, "Scalable MCP request failed"}
      nil -> {:error, "Scalable MCP returned an unexpected response"}
      {:error, _reason} = error -> error
      _ -> {:error, "Scalable MCP returned an unexpected response"}
    end
  rescue
    _ -> {:error, "Scalable MCP request failed"}
  catch
    :exit, _ -> {:error, "Scalable MCP request failed"}
  end

  defp notification(access_token, session, method, params) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "method" => method, "params" => params})

    case request(:post, access_token, session, body) do
      {:ok, status, _headers, _body} when status in 200..299 -> :ok
      _ -> {:error, "Scalable MCP initialization failed"}
    end
  rescue
    _ -> {:error, "Scalable MCP initialization failed"}
  catch
    :exit, _ -> {:error, "Scalable MCP initialization failed"}
  end

  defp close_session(_access_token, %{id: nil}), do: :ok

  defp close_session(access_token, session) do
    cleanup_session = %{
      session
      | deadline_ms: monotonic_ms() + @cleanup_timeout_ms
    }

    _ = request(:delete, access_token, cleanup_session, nil)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp request(method, access_token, session, body) do
    headers =
      %{
        "accept" => "application/json, text/event-stream",
        "authorization" => "Bearer " <> access_token,
        "content-type" => "application/json"
      }
      |> maybe_put_header("mcp-session-id", session.id)
      |> maybe_put_header("mcp-protocol-version", session.protocol_version)

    requester =
      Application.get_env(:mcp, :scalable_mcp_requester, &__MODULE__.default_request/5)

    timeout = min(@timeout_ms, session.deadline_ms - monotonic_ms())

    if timeout <= 0 do
      {:error, "Scalable MCP request deadline exceeded"}
    else
      do_request(requester, method, headers, body, timeout)
    end
  rescue
    _ -> {:error, "Scalable MCP request failed"}
  catch
    :exit, _ -> {:error, "Scalable MCP request failed"}
  end

  defp do_request(requester, method, headers, body, timeout) do
    case requester.(method, @endpoint, headers, body, timeout) do
      {:ok, status, response_headers, response_body}
      when is_integer(status) and is_list(response_headers) and is_binary(response_body) and
             byte_size(response_body) <= @max_response_bytes ->
        {:ok, status, response_headers, response_body}

      {:ok, _status, _headers, response_body}
      when is_binary(response_body) and byte_size(response_body) > @max_response_bytes ->
        {:error, "Scalable MCP response exceeded the size limit"}

      {:error, :response_too_large} ->
        {:error, "Scalable MCP response exceeded the size limit"}

      _ ->
        {:error, "Scalable MCP request failed"}
    end
  end

  @doc false
  def default_request(method, url, headers, body, timeout) when method in [:post, :delete] do
    Mcp.Scalable.HTTP.request(method, url, Map.to_list(headers), body,
      timeout: timeout,
      max_response_bytes: @max_response_bytes
    )
  end

  defp decode_messages(headers, body) do
    case response_header(headers, "content-type") |> media_type() do
      "application/json" -> decode_json_messages(body)
      "text/event-stream" -> decode_sse_messages(body)
      _ -> {:error, "Scalable MCP returned an unsupported content type"}
    end
  end

  defp decode_json_messages(body) do
    case Jason.decode(body) do
      {:ok, %{} = message} ->
        {:ok, [message]}

      {:ok, messages} when is_list(messages) and messages != [] ->
        if Enum.all?(messages, &is_map/1),
          do: {:ok, messages},
          else: {:error, "Scalable MCP returned invalid JSON"}

      _ ->
        {:error, "Scalable MCP returned invalid JSON"}
    end
  end

  defp decode_sse_messages(body) do
    messages =
      body
      |> String.split(~r/\r?\n\r?\n/, trim: true)
      |> Enum.flat_map(fn event ->
        data =
          event
          |> String.split(~r/\r?\n/)
          |> Enum.filter(&String.starts_with?(&1, "data:"))
          |> Enum.map_join("\n", fn line ->
            line |> String.replace_prefix("data:", "") |> String.trim_leading()
          end)

        case Jason.decode(data) do
          {:ok, %{} = message} -> [message]
          _ -> []
        end
      end)

    if messages == [],
      do: {:error, "Scalable MCP returned invalid event data"},
      else: {:ok, messages}
  end

  defp response_header(headers, wanted) do
    Enum.find_value(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == wanted, do: value

      _ ->
        nil
    end)
  end

  defp media_type(nil), do: nil

  defp media_type(value) do
    value
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  defp maybe_put_header(headers, _name, nil), do: headers
  defp maybe_put_header(headers, name, value), do: Map.put(headers, name, value)

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
