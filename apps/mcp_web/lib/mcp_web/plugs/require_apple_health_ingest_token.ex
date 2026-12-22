defmodule McpWeb.RequireAppleHealthIngestToken do
  @moduledoc """
  Bearer-token gate for the write-only Apple Health intake routes.

  The credential is deliberately write-only and separate from MCP OAuth. It
  permits acceptance of bounded, versioned Apple Health companion batches but
  grants no Health read surface. Unset configuration disables the endpoint;
  credentials shorter than 32 bytes or outside the RFC 6750 bearer-token
  character set also fail closed as unconfigured, and comparisons are exact
  and constant-time.
  """

  import Plug.Conn

  @min_token_bytes 32

  def init(opts), do: opts

  def call(conn, _opts) do
    configured = Application.get_env(:mcp, :apple_health_ingest_token)

    cond do
      not configured?(configured) ->
        deny(conn, 503, "Apple Health ingest is not configured")

      valid?(conn, configured) ->
        conn

      true ->
        deny(conn, 401, "unauthorized")
    end
  end

  defp valid?(conn, configured) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> secure_eq(token, configured)
      _ -> false
    end
  end

  defp secure_eq(left, right)
       when is_binary(left) and is_binary(right) and byte_size(left) == byte_size(right),
       do: Plug.Crypto.secure_compare(left, right)

  defp secure_eq(_left, _right), do: false

  defp configured?(value) when is_binary(value) and byte_size(value) >= @min_token_bytes do
    Mcp.Secrets.normalize_value("apple_health", "ingest_token", value) == {:ok, value}
  end

  defp configured?(_value), do: false

  defp deny(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
    |> halt()
  end
end
