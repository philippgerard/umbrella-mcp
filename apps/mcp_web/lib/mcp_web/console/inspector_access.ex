defmodule McpWeb.Console.InspectorAccess do
  @moduledoc """
  Shared session contract for the owner-only Inspector.

  Inspector authority is an absolute epoch-second deadline plus the credential
  id that satisfied the fresh WebAuthn ceremony. The deadline is never advanced
  by reads, LiveView reconnects, navigation, or asset requests. Removing the
  credential that opened the window revokes the window on the next check.
  """
  import Plug.Conn

  alias Mcp.Security.{InspectorGrants, SecretRevealGrants, StepUpChallenges}

  @window_seconds 15 * 60

  @doc "Current wall-clock epoch seconds (kept in one place for boundary checks)."
  def now, do: System.system_time(:second)

  @doc "Generate a browser-session binding id with 256 bits of entropy."
  def new_console_session_id,
    do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  @doc "Ensure a signed Console session has the id used to bind step-up challenges."
  def ensure_console_session_id(conn) do
    case get_session(conn, :console_session_id) do
      id when is_binary(id) and byte_size(id) >= 16 and byte_size(id) <= 128 ->
        {conn, id}

      _ ->
        id = new_console_session_id()
        {put_session(conn, :console_session_id, id), id}
    end
  end

  @doc "Revoke server-side authority and challenges bound to the current Console session."
  def revoke_console_session(conn) do
    case get_session(conn, :console_session_id) do
      id when is_binary(id) ->
        StepUpChallenges.invalidate(id, :inspector)
        StepUpChallenges.invalidate(id, :console_login)
        InspectorGrants.revoke(id)
        SecretRevealGrants.revoke_console_session(id)

      _ ->
        :ok
    end

    conn
    |> delete_session(:inspector_access_until)
    |> delete_session(:inspector_credential_id)
    |> delete_session(:inspector_credential_row_id)
  end

  @doc "Rotate the Console binding id and clear authority from the renewed cookie."
  def rotate_console_session_id(conn) do
    conn
    |> revoke_console_session()
    |> put_session(:console_session_id, new_console_session_id())
  end

  @doc "Renew the cookie and establish exactly one non-sliding 15-minute window."
  def grant(conn, credential_id, credential_row_id, granted_at \\ now())
      when is_binary(credential_id) and is_integer(credential_row_id) and
             is_integer(granted_at) do
    access_until = granted_at + @window_seconds

    conn =
      conn
      |> configure_session(renew: true)
      |> rotate_console_session_id()

    console_session_id = get_session(conn, :console_session_id)

    :ok =
      InspectorGrants.grant(
        console_session_id,
        access_until,
        credential_id,
        credential_row_id
      )

    conn
    |> put_session(:inspector_access_until, access_until)
    |> put_session(:inspector_credential_id, credential_id)
    |> put_session(:inspector_credential_row_id, credential_row_id)
    |> no_store()
  end

  @doc "True only while the absolute deadline and the proving credential remain valid."
  def valid?(session, checked_at \\ now())

  def valid?(session, checked_at) when is_map(session) and is_integer(checked_at) do
    access_until = session_value(session, :inspector_access_until)
    credential_id = session_value(session, :inspector_credential_id)
    credential_row_id = session_value(session, :inspector_credential_row_id)
    console_session_id = session_value(session, :console_session_id)

    is_integer(access_until) and access_until > checked_at and
      is_binary(credential_id) and is_integer(credential_row_id) and
      server_grant_active?(
        console_session_id,
        access_until,
        credential_id,
        credential_row_id,
        checked_at
      ) and credential_active?(credential_id, credential_row_id)
  end

  def valid?(_session, _checked_at), do: false

  @doc "Read the fixed Inspector deadline from a Plug or LiveView session map."
  def access_until(session) when is_map(session),
    do: session_value(session, :inspector_access_until)

  @doc "Build a safe return path from the current Inspector request."
  def request_return_to(%Plug.Conn{} = conn) do
    candidate =
      case conn.query_string do
        query when is_binary(query) and query != "" -> conn.request_path <> "?" <> query
        _ -> conn.request_path
      end

    StepUpChallenges.sanitize_return_to(candidate)
  end

  @doc "Path to the unlock ceremony with a sanitized Inspector destination."
  def unlock_path(return_to) do
    safe = StepUpChallenges.sanitize_return_to(return_to)
    "/inspector/unlock?" <> URI.encode_query(%{"return_to" => safe})
  end

  @doc "Sensitive Console responses must never enter browser or intermediary caches."
  def no_store(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("pragma", "no-cache")
    |> put_resp_header("x-content-type-options", "nosniff")
  end

  defp server_grant_active?(
         console_session_id,
         access_until,
         credential_id,
         credential_row_id,
         checked_at
       ) do
    InspectorGrants.valid?(
      console_session_id,
      access_until,
      credential_id,
      credential_row_id,
      checked_at
    )
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp credential_active?(credential_id, credential_row_id) do
    case Mcp.Webauthn.get_by_credential_id(credential_id) do
      %{id: ^credential_row_id} -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp session_value(session, key) do
    Map.get(session, key) || Map.get(session, Atom.to_string(key))
  end
end
