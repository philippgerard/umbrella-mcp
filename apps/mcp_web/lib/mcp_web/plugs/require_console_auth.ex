defmodule McpWeb.Console.RequireConsoleAuth do
  @moduledoc """
  Session gate for the Console. Phase 1 = owner password login. Phase 2 adds the
  passkey/WebAuthn ladder and per-action approval (§13). The network perimeter
  (Tailscale-only) is enforced separately at the infra layer.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  def init(opts), do: opts

  def call(conn, _opts) do
    if get_session(conn, :console_authed) do
      conn
    else
      conn
      |> remember_return_to()
      |> redirect(to: "/login")
      |> halt()
    end
  end

  defp remember_return_to(%Plug.Conn{method: "GET", request_path: path} = conn)
       when is_binary(path) and path != "" and path != "/login" do
    put_session(conn, :console_return_to, path)
  end

  defp remember_return_to(conn), do: conn
end
