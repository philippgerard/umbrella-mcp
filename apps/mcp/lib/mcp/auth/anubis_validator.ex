defmodule Mcp.Auth.AnubisValidator do
  @moduledoc """
  Bridges our opaque-token Auth context into anubis's authorization layer so
  `tools/list` is filtered and `tools/call` is denied per the connection's
  granted scopes (§10.0). anubis calls `validate_token/2` on every `/mcp`
  request, so scope changes/revocations take effect on the NEXT call (live).
  """
  @behaviour Anubis.Server.Authorization.Validator

  alias Mcp.Auth

  @impl true
  def validate_token(token, _config) do
    case Auth.verify_access_token(token) do
      {:ok, claims} ->
        # `scope` (string) -> anubis derives `scopes`; `aud` is checked against
        # the configured resource. Expiry is already enforced in verify_access_token.
        {:ok,
         %{
           sub: claims.sub,
           aud: claims.resource,
           scope: claims.scope,
           client_id: claims.client_id
         }}

      {:error, reason} ->
        # Not an OAuth access token — try a named service token (agent
        # runtimes, automations, cron). Same claims shape, so tools/list
        # filtering + tools/call denial are identical to an OAuth connection.
        case Mcp.Auth.ServiceTokens.verify(token) do
          {:ok, st} ->
            Mcp.Auth.ServiceTokens.record_use(st.id)

            {:ok,
             %{
               sub: "service:" <> st.name,
               aud: Mcp.Auth.Config.resource(),
               scope: st.scope,
               service_token_id: st.id,
               client_id: "service:" <> st.name
             }}

          :error ->
            {:error, reason}
        end
    end
  end
end
