defmodule McpWeb.Console.RequireInspectorAccess do
  @moduledoc """
  HTTP gate for every Inspector page and logical asset route.

  The ordinary Console session must already have been checked by the preceding
  pipeline. This second gate requires a still-live, fresh-passkey Inspector
  window and redirects to the ceremony without ever widening `return_to` beyond
  `/inspector`.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  alias McpWeb.Console.InspectorAccess

  def init(opts), do: opts

  def call(conn, _opts) do
    conn = InspectorAccess.no_store(conn)

    cond do
      get_session(conn, :console_authed) != true ->
        conn
        |> InspectorAccess.revoke_console_session()
        |> redirect(to: "/login")
        |> halt()

      InspectorAccess.valid?(get_session(conn)) ->
        conn

      true ->
        return_to = InspectorAccess.request_return_to(conn)

        conn
        |> InspectorAccess.revoke_console_session()
        |> redirect(to: InspectorAccess.unlock_path(return_to))
        |> halt()
    end
  end
end
