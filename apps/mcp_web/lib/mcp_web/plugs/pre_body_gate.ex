defmodule McpWeb.Plugs.PreBodyGate do
  @moduledoc """
  Cheap internet-edge checks that must run before `Plug.Parsers` consumes a body.

  The Router remains the authoritative route/scope boundary and repeats the
  credential plugs. This gate moves declared-length rejection, the existing
  per-IP write/auth throttles, and credential validation for body-bearing
  protected endpoints ahead of multipart/JSON parsing. Successful rate-limit
  checks are marked in `conn.private` so the matching Router pipeline does not
  charge the same request twice.
  """

  import Plug.Conn

  alias McpWeb.Plugs.{BodyParsers, RateLimit}

  @rate_limits %{
    {"POST", "/food-photo"} => [bucket: :upload_image, limit: 60, window_ms: 60_000],
    {"POST", "/upload-document"} => [
      bucket: :upload_document,
      limit: 30,
      window_ms: 60_000
    ],
    {"POST", "/location"} => [bucket: :location_ingest, limit: 240, window_ms: 60_000],
    {"POST", "/health/apple/batches"} => [
      bucket: :apple_health_ingest,
      limit: 120,
      window_ms: 60_000
    ],
    {"POST", "/crm/chat-activity/batches"} => [
      bucket: :beeper_chat_ingest,
      limit: 120,
      window_ms: 60_000
    ],
    {"POST", "/crm/chat-activity/preflight"} => [
      bucket: :beeper_chat_preflight,
      # Destination recovery can probe each of the 32 supported account lanes
      # once during recovery and once again during synchronization.
      limit: 64,
      window_ms: 60_000
    ],
    {"POST", "/crm/chat-activity/writer-lease"} => [
      bucket: :beeper_chat_writer_lease,
      limit: 30,
      window_ms: 60_000
    ],
    # Its own bucket: this side channel must never be able to starve real
    # Apple Health ingest by consuming its request budget.
    {"POST", "/health/apple/scan-status"} => [
      bucket: :apple_health_scan_status,
      limit: 30,
      window_ms: 60_000
    ],
    {"POST", "/oauth/authorize"} => [
      bucket: :oauth_authorize,
      limit: 30,
      window_ms: 60_000
    ],
    {"POST", "/oauth/token"} => [bucket: :oauth_token, limit: 60, window_ms: 60_000],
    {"POST", "/oauth/register"} => [
      bucket: :oauth_register,
      limit: 10,
      window_ms: 60_000
    ],
    {"POST", "/oauth/scalable/complete"} => [
      bucket: :oauth_provider,
      limit: 60,
      window_ms: 60_000
    ]
  }

  def init(opts), do: opts

  def call(conn, _opts) do
    conn
    |> reject_declared_oversize()
    |> maybe_rate_limit()
    |> maybe_authenticate()
  end

  defp reject_declared_oversize(%Plug.Conn{halted: true} = conn), do: conn

  defp reject_declared_oversize(conn) do
    max_bytes = BodyParsers.max_bytes(conn)

    case get_req_header(conn, "content-length") do
      [] ->
        conn

      [raw] ->
        case Integer.parse(raw) do
          {length, ""} when length >= 0 and length <= max_bytes ->
            conn

          {length, ""} when length > max_bytes ->
            deny(conn, 413, "request body too large")

          _ ->
            deny(conn, 400, "invalid content-length")
        end

      _ ->
        deny(conn, 400, "invalid content-length")
    end
  end

  defp maybe_rate_limit(%Plug.Conn{halted: true} = conn), do: conn

  defp maybe_rate_limit(conn) do
    case rate_limit_opts(conn) do
      nil ->
        conn

      opts ->
        conn = RateLimit.call(conn, opts)

        if conn.halted do
          conn
        else
          checked = conn.private |> Map.get(:mcp_pre_body_rate_limits, []) |> List.wrap()
          put_private(conn, :mcp_pre_body_rate_limits, [Keyword.fetch!(opts, :bucket) | checked])
        end
    end
  end

  defp maybe_authenticate(%Plug.Conn{halted: true} = conn), do: conn

  defp maybe_authenticate(%Plug.Conn{method: "POST", path_info: ["food-photo"]} = conn),
    do: McpWeb.RequireUploadToken.call(conn, [])

  defp maybe_authenticate(%Plug.Conn{method: "POST", path_info: ["upload-document"]} = conn),
    do: McpWeb.RequireDocUploadToken.call(conn, [])

  defp maybe_authenticate(%Plug.Conn{method: "POST", path_info: ["location"]} = conn),
    do: McpWeb.RequireLocationIngestToken.call(conn, [])

  defp maybe_authenticate(
         %Plug.Conn{method: "POST", path_info: ["health", "apple", "batches"]} = conn
       ),
       do: McpWeb.RequireAppleHealthIngestToken.call(conn, [])

  defp maybe_authenticate(
         %Plug.Conn{method: "POST", path_info: ["crm", "chat-activity", "batches"]} = conn
       ),
       do: McpWeb.RequireBeeperIngestToken.call(conn, [])

  defp maybe_authenticate(%Plug.Conn{path_info: ["crm", "chat-activity", "batches"]} = conn),
    do: deny(conn, 405, "method not allowed")

  defp maybe_authenticate(
         %Plug.Conn{method: "POST", path_info: ["crm", "chat-activity", "preflight"]} = conn
       ),
       do: McpWeb.RequireBeeperIngestToken.call(conn, [])

  defp maybe_authenticate(%Plug.Conn{path_info: ["crm", "chat-activity", "preflight"]} = conn),
    do: deny(conn, 405, "method not allowed")

  defp maybe_authenticate(
         %Plug.Conn{method: "POST", path_info: ["crm", "chat-activity", "writer-lease"]} = conn
       ),
       do: McpWeb.RequireBeeperIngestToken.call(conn, [])

  defp maybe_authenticate(%Plug.Conn{path_info: ["crm", "chat-activity", "writer-lease"]} = conn),
    do: deny(conn, 405, "method not allowed")

  defp maybe_authenticate(
         %Plug.Conn{
           method: "PUT",
           path_info: ["health", "apple", "series", "chunks"]
         } = conn
       ),
       do: McpWeb.RequireAppleHealthIngestToken.call(conn, [])

  defp maybe_authenticate(
         %Plug.Conn{method: "POST", path_info: ["health", "apple", "scan-status"]} = conn
       ),
       do: McpWeb.RequireAppleHealthIngestToken.call(conn, [])

  defp maybe_authenticate(conn) do
    if mcp_path?(conn.path_info) do
      McpWeb.RequireMcpAuth.call(conn, [])
    else
      conn
    end
  end

  defp mcp_path?(["mcp" | _rest]), do: true
  defp mcp_path?(_path), do: false

  defp normalized_path(%Plug.Conn{path_info: path_info}) do
    "/" <> Enum.join(path_info, "/")
  end

  defp rate_limit_opts(%Plug.Conn{
         method: "PUT",
         path_info: ["health", "apple", "series", "chunks"]
       }),
       do: [bucket: :apple_health_ingest, limit: 120, window_ms: 60_000]

  defp rate_limit_opts(conn),
    do: Map.get(@rate_limits, {conn.method, normalized_path(conn)})

  defp deny(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
    |> halt()
  end
end
