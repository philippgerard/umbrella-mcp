defmodule McpWeb.ConsoleEndpoint do
  @moduledoc """
  The Console admin endpoint — a distinct `Phoenix.Endpoint` (own cookie, CSP,
  port) from the public `/mcp` endpoint. Bound to loopback in prod and published
  onto the tailnet by a Tailscale sidecar; never on the public internet.
  """
  use Phoenix.Endpoint, otp_app: :mcp_web

  @session_options [
    store: :cookie,
    key: "_mcp_console_key",
    signing_salt: "console-sign",
    same_site: "Lax",
    http_only: true,
    # Bounded session lifetime: the Console cookie expires after 7 days instead
    # of living as an unbounded browser-session cookie, capping how long a
    # stolen cookie stays usable.
    max_age: 604_800,
    # Secure only in prod (Console served over the Tailscale TLS origin) — dev
    # serves over http://localhost, where a Secure cookie would break login.
    secure: Application.compile_env(:mcp_web, :secure_cookies, false)
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: [connect_info: [session: @session_options]]

  # Before Plug.RequestId/Plug.Telemetry on purpose — see McpWeb.Plugs.Healthz.
  plug McpWeb.Plugs.Healthz

  plug Plug.Static,
    at: "/",
    from: :mcp_web,
    gzip: not code_reloading?,
    only: McpWeb.static_paths()

  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug McpWeb.ConsoleRouter
end
