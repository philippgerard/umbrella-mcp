defmodule McpWeb.OAuth.TokenController do
  @moduledoc "OAuth 2.1 token endpoint: authorization_code + refresh_token grants."
  use McpWeb, :controller

  alias Mcp.Auth

  def create(conn, %{"grant_type" => "authorization_code"} = params) do
    case Auth.exchange_authorization_code(params) do
      {:ok, tokens} -> json_tokens(conn, tokens)
      {:error, reason} -> error(conn, reason)
    end
  end

  def create(conn, %{"grant_type" => "refresh_token"} = params) do
    case Auth.refresh(params) do
      {:ok, tokens} -> json_tokens(conn, tokens)
      {:error, reason} -> error(conn, reason)
    end
  end

  def create(conn, _params), do: error(conn, :unsupported_grant_type)

  defp json_tokens(conn, tokens) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
    |> json(tokens)
  end

  defp error(conn, reason) do
    conn
    |> put_status(:bad_request)
    |> put_resp_header("cache-control", "no-store")
    |> json(%{"error" => to_string(reason)})
  end
end
