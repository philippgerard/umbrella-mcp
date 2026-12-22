defmodule McpWeb.Console.OnMount do
  @moduledoc """
  LiveView auth hook for the Console. Mirrors `RequireConsoleAuth` (the plug that
  gates the dead render) for the live socket: a session without `:console_authed`
  is redirected to /login. Phase 2 adds the passkey ladder + per-action approval.
  """
  import Phoenix.LiveView
  import Phoenix.Component, only: [assign: 3]

  def on_mount(:default, _params, session, socket) do
    if session["console_authed"] do
      {:cont,
       socket
       |> assign(:console_authed, true)
       |> assign(:console_session_id, valid_console_session_id(session["console_session_id"]))}
    else
      {:halt, redirect(socket, to: "/login")}
    end
  end

  defp valid_console_session_id(id)
       when is_binary(id) and byte_size(id) >= 16 and byte_size(id) <= 128,
       do: id

  defp valid_console_session_id(_id), do: nil
end
