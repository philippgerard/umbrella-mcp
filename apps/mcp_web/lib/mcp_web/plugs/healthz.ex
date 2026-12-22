defmodule McpWeb.Plugs.Healthz do
  @moduledoc """
  Liveness probe for the Console endpoint.

  Mounted ahead of `Plug.RequestId` and `Plug.Telemetry` so the container
  healthcheck and the Tailscale watchdog — which each poll every 30s — never
  reach the request logger. They previously probed `/login`, and those two lines
  per probe accounted for roughly 93% of the container's stdout. Since
  `docker logs` is bounded by a line cap rather than a time range, that noise
  was the difference between reading a day of history and reading an hour of it
  when diagnosing an incident.

  Deliberately answers before the session, parser and router plugs: the probe
  exists to prove the endpoint accepts and answers HTTP on its port inside the
  shared network namespace, not to exercise the Console. It allocates no
  session cookie and renders no LiveView.
  """

  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{request_path: "/healthz"} = conn, _opts) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, "ok")
    |> halt()
  end

  def call(conn, _opts), do: conn
end
