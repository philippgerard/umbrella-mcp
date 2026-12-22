defmodule McpWeb.WellKnownController do
  use McpWeb, :controller

  alias Mcp.Auth.Config

  def authorization_server(conn, _params) do
    conn
    |> allow_cors()
    |> json(Config.authorization_server_metadata())
  end

  def protected_resource(conn, _params) do
    conn
    |> allow_cors()
    |> json(Config.protected_resource_metadata())
  end

  defp allow_cors(conn) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET, OPTIONS")
  end
end
