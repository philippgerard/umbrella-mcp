defmodule McpWeb.RequireDocUploadToken do
  @moduledoc """
  Bearer-token gate for `POST /upload-document` — the out-of-band document
  upload into the vault (scripts, agents, scanner side-channels). Same design as
  `McpWeb.RequireUploadToken` (food photos): a single shared static token
  (`DOC_UPLOAD_TOKEN`), deliberately separate from the `/mcp` OAuth substrate
  so a non-interactive uploader needs no OAuth flow. The token only guards the
  ability to ADD documents — reading them still requires vault:read over MCP
  or the Console.

  Fail-closed: 503 when no token is configured server-side, 401 on
  missing/invalid. Constant-time comparison.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    configured = Application.get_env(:mcp, :doc_upload_token)

    cond do
      not (is_binary(configured) and configured != "") ->
        deny(conn, 503, "document upload is not configured")

      valid?(conn, configured) ->
        conn

      true ->
        deny(conn, 401, "unauthorized")
    end
  end

  defp valid?(conn, configured) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] -> secure_eq(String.trim(token), configured)
      _ -> false
    end
  end

  defp secure_eq(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b),
    do: :crypto.hash(:sha256, a) == :crypto.hash(:sha256, b)

  defp secure_eq(_, _), do: false

  defp deny(conn, status, msg) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: msg}))
    |> halt()
  end
end
