defmodule McpWeb.RequireUploadToken do
  @moduledoc """
  Bearer-token gate for the out-of-band food-photo side-channel. This is a
  deliberately SEPARATE, simpler credential than the `/mcp` OAuth substrate: a
  single shared static token (`IMAGE_UPLOAD_TOKEN`) so a non-interactive uploader
  needs no OAuth flow.

  `POST /food-photo` authorizes creating or reusing a Food entry and queueing its
  analysis. It grants no read access.

  Fail-closed: 503 when no token is configured server-side, 401 on missing/invalid.
  Constant-time comparison.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    configured = Application.get_env(:mcp, :image_upload_token)

    cond do
      not (is_binary(configured) and configured != "") ->
        deny(conn, 503, "image upload is not configured")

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
