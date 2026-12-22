defmodule McpWeb.Console.InspectorOnMount do
  @moduledoc """
  LiveView half of the Inspector access boundary.

  The HTTP plug protects the dead render. This hook independently protects the
  live socket and attaches guards ahead of every parameter change, client event,
  and process message. A timer redirects an otherwise-idle Inspector as soon as
  its fixed deadline arrives; no callback refreshes that deadline.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, redirect: 2]

  alias McpWeb.Console.InspectorAccess

  def on_mount(:default, _params, session, socket) do
    cond do
      session_value(session, :console_authed) != true ->
        {:halt, redirect(socket, to: "/login")}

      not InspectorAccess.valid?(session) ->
        {:halt, redirect_to_unlock(socket, "/inspector")}

      true ->
        socket =
          socket
          |> assign(:inspector_access_until, InspectorAccess.access_until(session))
          |> assign(:inspector_credential_id, session_value(session, :inspector_credential_id))
          |> assign(
            :inspector_credential_row_id,
            session_value(session, :inspector_credential_row_id)
          )
          |> assign(:inspector_console_session_id, session_value(session, :console_session_id))
          |> assign(:inspector_return_to, "/inspector")
          |> attach_hook(:inspector_access_params, :handle_params, &guard_params/3)
          |> attach_hook(:inspector_access_events, :handle_event, &guard_event/3)
          |> attach_hook(:inspector_access_info, :handle_info, &guard_info/2)
          |> attach_hook(:inspector_access_async, :handle_async, &guard_async/3)
          |> schedule_expiry()

        {:cont, socket}
    end
  end

  @doc false
  def guard_params(_params, uri, socket) do
    return_to = return_to_from_uri(uri)
    socket = assign(socket, :inspector_return_to, return_to)
    authorize(socket)
  end

  @doc false
  def guard_event(_event, _params, socket), do: authorize(socket)

  @doc false
  def guard_async(_name, _result, socket), do: authorize(socket)

  @doc false
  def guard_info(:inspector_access_expired, socket) do
    if socket_valid?(socket) do
      # A backwards wall-clock correction can make the first timer early. Keep
      # the internal message away from the LiveView and schedule the same fixed
      # deadline again; this never extends it.
      {:halt, schedule_expiry(socket)}
    else
      {:halt, redirect_to_unlock(socket, current_return_to(socket))}
    end
  end

  def guard_info(_message, socket), do: authorize(socket)

  defp authorize(socket) do
    if socket_valid?(socket) do
      {:cont, socket}
    else
      {:halt, redirect_to_unlock(socket, current_return_to(socket))}
    end
  end

  defp socket_valid?(socket) do
    InspectorAccess.valid?(%{
      "console_session_id" => socket.assigns[:inspector_console_session_id],
      "inspector_access_until" => socket.assigns[:inspector_access_until],
      "inspector_credential_id" => socket.assigns[:inspector_credential_id],
      "inspector_credential_row_id" => socket.assigns[:inspector_credential_row_id]
    })
  end

  defp schedule_expiry(socket) do
    if connected?(socket) do
      access_until = socket.assigns[:inspector_access_until]

      delay_ms =
        if is_integer(access_until) do
          max(access_until * 1_000 - System.system_time(:millisecond), 0)
        else
          0
        end

      Process.send_after(self(), :inspector_access_expired, delay_ms)
    end

    socket
  end

  defp redirect_to_unlock(socket, return_to),
    do: redirect(socket, to: InspectorAccess.unlock_path(return_to))

  defp current_return_to(socket), do: socket.assigns[:inspector_return_to] || "/inspector"

  defp return_to_from_uri(uri) when is_binary(uri) do
    parsed = URI.parse(uri)

    candidate =
      case parsed.query do
        query when is_binary(query) and query != "" -> (parsed.path || "") <> "?" <> query
        _ -> parsed.path || ""
      end

    Mcp.Security.StepUpChallenges.sanitize_return_to(candidate)
  rescue
    _ -> "/inspector"
  end

  defp return_to_from_uri(_uri), do: "/inspector"

  defp session_value(session, key) when is_map(session) do
    Map.get(session, key) || Map.get(session, Atom.to_string(key))
  end

  defp session_value(_session, _key), do: nil
end
