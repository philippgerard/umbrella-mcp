defmodule McpWeb.Plugs.McpExtensions do
  @moduledoc """
  Serves the extension methods absent from Anubis 2.2's closed request schema.
  The router runs the shared bearer gate first. Core methods (including the
  tool call that creates a task) and all session-era traffic go through Anubis.
  """
  import Plug.Conn

  alias Anubis.MCP.Error
  alias Anubis.Protocol.Schema
  alias Anubis.Server.Stateless
  alias McpWeb.RequireMcpAuth

  @version "2026-07-28"
  @skill_methods ~w(skills/list skills/get)
  @task_methods ~w(tasks/get tasks/update tasks/cancel)
  @task_extension "io.modelcontextprotocol/tasks"

  def init(opts), do: opts

  # Pass-through media types leave the body unread; forwarding one would let
  # the SDK decode a continuation after this gate had already checked it.
  def call(%{method: "POST", body_params: %Plug.Conn.Unfetched{}} = conn, _opts),
    do: error(conn, nil, 415, -32_600, "MCP requests require a parsed JSON body")

  # Legacy protocol schemas discard unknown fields. Check continuation markers
  # before decoding, so retrying against an older session cannot repeat a write.
  def call(
        %{method: "POST", body_params: %{"method" => "tools/call", "params" => params} = body} =
          conn,
        _opts
      )
      when is_map_key(params, "inputResponses") or is_map_key(params, "requestState") do
    if get_req_header(conn, "mcp-protocol-version") == [@version] and
         match?(
           %{
             "_meta" => %{"io.modelcontextprotocol/protocolVersion" => @version},
             "requestState" => state
           }
           when is_binary(state) and byte_size(state) > 0,
           params
         ) do
      conn
    else
      id = if valid_id?(body["id"]), do: body["id"]

      error(
        conn,
        id,
        400,
        -32_602,
        "Approval continuation requires its original protocol and signed requestState"
      )
    end
  end

  def call(%{method: "POST", body_params: %{"method" => method} = body} = conn, _opts)
      when method in @skill_methods or method in @task_methods do
    if get_req_header(conn, "mcp-protocol-version") == [@version] do
      conn |> RequireMcpAuth.authenticate() |> serve(method, body)
    else
      conn
    end
  end

  def call(conn, _opts), do: conn

  defp serve(%{halted: true} = conn, _method, _body), do: conn

  defp serve(conn, method, body) do
    claims = conn.assigns.mcp_auth
    id = body["id"]

    cond do
      claims.resource != Mcp.Auth.Config.resource() ->
        conn
        |> put_resp_header("www-authenticate", ~s(Bearer error="invalid_token"))
        |> error(nil, 401, -32_000, "Invalid resource audience")

      not accepts_json?(conn) ->
        error(conn, nil, 406, -32_600, "Client must accept application/json")

      body["jsonrpc"] != "2.0" or not valid_id?(id) or Map.has_key?(body, "_json") ->
        error(conn, nil, 400, -32_600, "Invalid JSON-RPC request")

      not valid_meta?(body["params"]) ->
        error(conn, id, 400, -32_602, "Invalid per-request metadata")

      get_req_header(conn, "mcp-method") != [method] or duplicate_mirror?(conn) or
          body["params"]["_meta"]["io.modelcontextprotocol/protocolVersion"] != @version ->
        error(conn, id, 400, -32_020, "MCP header mismatch")

      true ->
        dispatch(conn, id, method, body["params"], claims)
    end
  end

  defp dispatch(conn, id, method, params, claims) do
    capabilities = params["_meta"]["io.modelcontextprotocol/clientCapabilities"]
    # These extension methods don't enter the Anubis token validator.
    if token_id = claims[:service_token_id], do: Mcp.Auth.ServiceTokens.record_use(token_id)

    result =
      cond do
        method in @skill_methods ->
          Mcp.Skills.handle(method, params, String.split(claims.scope))

        match?(
          %{"extensions" => %{@task_extension => settings}} when is_map(settings),
          capabilities
        ) ->
          Mcp.Insights.ScanTasks.dispatch(method, params, claims)

        true ->
          {:error,
           Error.missing_required_client_capability(%{"extensions" => %{@task_extension => %{}}})}
      end

    case result do
      {:ok, result} ->
        wire = Stateless.shape_result(result, Mcp.Server.server_info())
        respond(conn, 200, %{"jsonrpc" => "2.0", "id" => id, "result" => wire})

      {:error, %Error{} = error} ->
        respond(conn, 400, Error.build_json_rpc(error, id))

      {:error, code, message} ->
        error(conn, id, if(code == -32_601, do: 404, else: 200), code, message)
    end
  end

  defp valid_meta?(%{"_meta" => meta}) when is_map(meta),
    do: Schema.validate_request_meta(meta) == :ok and valid_id?(Map.get(meta, "progressToken", 0))

  defp valid_meta?(_), do: false

  defp valid_id?(id) when is_binary(id), do: byte_size(id) <= 256

  defp valid_id?(id),
    do: is_integer(id) and id >= -9_223_372_036_854_775_808 and id <= 9_223_372_036_854_775_807

  defp duplicate_mirror?(conn) do
    conn.req_headers
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(&(&1 in ["mcp-name", "mcp-method"] or String.starts_with?(&1, "mcp-param-")))
    |> Enum.frequencies()
    |> Enum.any?(fn {_name, count} -> count > 1 end)
  end

  defp accepts_json?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn range ->
      case Plug.Conn.Utils.media_type(String.trim(range)) do
        {:ok, "application", "json", params} ->
          case Float.parse(Map.get(params, "q", "1")) do
            {quality, ""} -> quality > 0 and quality <= 1
            _other -> false
          end

        _ ->
          false
      end
    end)
  end

  defp error(conn, id, status, code, message),
    do:
      respond(conn, status, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => code, "message" => message}
      })

  defp respond(conn, status, response) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(response))
    |> halt()
  end
end
