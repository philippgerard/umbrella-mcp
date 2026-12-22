defmodule McpWeb.RequireLocationIngestToken do
  @moduledoc """
  Static-token gate for public location observation ingest.

  Clients commonly send HTTP Basic auth. The Basic username is deliberately
  ignored for mobile-client compatibility; the configured
  `:location_ingest_token` must match the Basic password or the entire Bearer
  token. Comparisons are constant-time and fail closed.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    configured = Application.get_env(:mcp, :location_ingest_token)

    cond do
      not (is_binary(configured) and configured != "") ->
        deny(conn, 503, "location ingest is not configured")

      valid?(conn, configured) ->
        conn

      true ->
        deny(conn, 401, "unauthorized")
    end
  end

  defp valid?(conn, configured) do
    conn
    |> get_req_header("authorization")
    |> Enum.any?(&authorized?(&1, configured))
  end

  defp authorized?("Bearer " <> token, configured), do: secure_eq(String.trim(token), configured)

  defp authorized?("Basic " <> encoded, configured) do
    with {:ok, decoded} <- Base.decode64(String.trim(encoded)),
         [_user, password] <- String.split(decoded, ":", parts: 2) do
      secure_eq(password, configured)
    else
      _ -> false
    end
  end

  defp authorized?(_, _), do: false

  defp secure_eq(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b),
    do: Plug.Crypto.secure_compare(a, b)

  defp secure_eq(_, _), do: false

  defp deny(conn, status, msg) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: msg}))
    |> halt()
  end
end
