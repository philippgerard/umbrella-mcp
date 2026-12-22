defmodule McpWeb.RequireBeeperIngestToken do
  @moduledoc """
  Constant-time bearer-token gate for the Beeper chat batch, non-mutating
  preflight, and coordinating writer-lease routes.

  It is independent from both Beeper Desktop's local read token and MCP OAuth.
  Unset or malformed configuration disables the endpoints with 503.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    configured = Application.get_env(:mcp, :beeper_ingest_token)

    cond do
      not configured?(configured) -> deny(conn, 503, "Beeper ingest is not configured")
      valid?(conn, configured) -> conn
      true -> deny(conn, 401, "unauthorized")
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

  defp configured?(value) when is_binary(value) do
    Mcp.Secrets.normalize_value("beeper", "ingest_token", value) == {:ok, value}
  end

  defp configured?(_value), do: false

  defp deny(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
    |> halt()
  end
end
