defmodule McpWeb.ConsoleHealthzTest do
  @moduledoc """
  The Console liveness probe. Two probes poll it every 30s (the container
  healthcheck and the Tailscale watchdog), so the point of the plug is as much
  what it *skips* as what it returns: it must answer before the request logger,
  or its own traffic evicts the lines an operator needs when reading
  `docker logs` during an incident.
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    # Only the /login control request needs a repo (it renders the passkey
    # section). /healthz deliberately touches nothing.
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "GET /healthz answers 200 without authentication" do
    conn = get(build_conn(), "/healthz")

    assert conn.status == 200
    assert conn.resp_body == "ok"
    # Not a redirect to the Console login — the probe has no credentials.
    refute conn.halted and conn.status in [301, 302]
  end

  test "GET /healthz emits no endpoint telemetry, so it is never logged" do
    handler = "console-healthz-telemetry-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach_many(
      handler,
      [[:phoenix, :endpoint, :start], [:phoenix, :endpoint, :stop]],
      fn event, _measurements, metadata, _config ->
        send(parent, {:endpoint_telemetry, event, metadata.conn.request_path})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    get(build_conn(), "/healthz")
    refute_received {:endpoint_telemetry, _event, "/healthz"}

    # Control: a normal Console request still goes through Plug.Telemetry, so
    # the silence above is specific to the probe and not a broken handler.
    get(build_conn(), "/login")
    assert_received {:endpoint_telemetry, [:phoenix, :endpoint, :stop], "/login"}
  end

  test "GET /healthz allocates no Console session cookie" do
    conn = get(build_conn(), "/healthz")

    refute Map.has_key?(conn.resp_cookies, "_mcp_console_key")
  end
end
