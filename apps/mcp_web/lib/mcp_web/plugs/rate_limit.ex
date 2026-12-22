defmodule McpWeb.Plugs.RateLimit do
  @moduledoc """
  A fixed-window request cap on the internet-facing auth endpoints, backed by
  `Mcp.Security.RateLimiter`. Keyed on the socket peer by default. A deployment
  may explicitly trust the right-most `X-Forwarded-For` hop only when its
  reverse proxy is the sole path to the application port. On exceed it returns
  `429` + `Retry-After`.

  Usage (in a pipeline): `plug McpWeb.Plugs.RateLimit, bucket: :oauth_authorize, limit: 30`.
  """
  import Plug.Conn
  alias Mcp.Security.RateLimiter

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    bucket = Keyword.fetch!(opts, :bucket)

    if pre_body_checked?(conn, bucket) do
      conn
    else
      do_call(conn, bucket, opts)
    end
  end

  defp do_call(conn, bucket, opts) do
    if Application.get_env(:mcp, :rate_limit_enabled, true) do
      limit = Keyword.fetch!(opts, :limit)
      window = Keyword.get(opts, :window_ms, 60_000)

      case RateLimiter.hit(bucket, client_ip(conn), limit, window) do
        :ok -> conn
        {:error, retry_after} -> reject(conn, retry_after)
      end
    else
      conn
    end
  end

  defp pre_body_checked?(conn, bucket) do
    conn.private
    |> Map.get(:mcp_pre_body_rate_limits, [])
    |> List.wrap()
    |> Enum.member?(bucket)
  end

  @doc """
  Best-effort client IP. Socket peer identity is the fail-closed default because
  an untrusted direct client can forge `X-Forwarded-For`. When
  `:trust_x_forwarded_for` is explicitly enabled behind ONE trusted proxy, the
  right-most entry is the address that proxy observed (client-supplied entries
  are to its left).
  """
  @spec client_ip(Plug.Conn.t()) :: String.t()
  def client_ip(conn) do
    if Application.get_env(:mcp, :trust_x_forwarded_for, false) do
      case get_req_header(conn, "x-forwarded-for") do
        [xff | _] when is_binary(xff) ->
          xff |> String.split(",") |> List.last() |> to_string() |> String.trim()

        _ ->
          socket_peer(conn)
      end
    else
      socket_peer(conn)
    end
  end

  defp socket_peer(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

  defp reject(conn, retry_after) do
    body =
      Jason.encode!(%{
        error: "rate_limited",
        error_description: "Too many requests. Retry in #{retry_after}s."
      })

    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> put_resp_content_type("application/json")
    |> send_resp(429, body)
    |> halt()
  end
end
