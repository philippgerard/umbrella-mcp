defmodule McpWeb.RequireMcpAuth do
  @moduledoc """
  Resource-server bearer gate for `/mcp`. Validates the opaque access token and,
  on failure, emits the RFC 9728 `WWW-Authenticate` challenge so connectors can
  auto-discover the authorization server.
  """
  import Plug.Conn

  alias Mcp.Auth
  alias Mcp.Auth.Config

  def init(opts), do: opts

  def call(%Plug.Conn{assigns: %{mcp_auth: claims}} = conn, _opts) when is_map(claims), do: conn

  def call(conn, _opts), do: authenticate(conn)

  @doc "Resolve the bearer at dispatch time, including revocation and scope changes since pre-body admission."
  def authenticate(conn) do
    with {:ok, token} <- bearer(conn),
         {:ok, claims} <- resolve(token) do
      assign(conn, :mcp_auth, claims)
    else
      {:error, :missing} -> unauthorized(conn, nil)
      {:error, _} -> unauthorized(conn, "invalid_token")
    end
  end

  # An OAuth access token OR a named service token (agents, automations, cron) — both resolve
  # to the same claims shape (`%{sub, scope, client_id, resource}`) so the request
  # log + the anubis scope gate treat them identically.
  defp resolve(token) do
    case Auth.verify_access_token(token) do
      {:ok, claims} ->
        {:ok, claims}

      {:error, _} ->
        case Mcp.Auth.ServiceTokens.verify(token) do
          {:ok, st} ->
            {:ok,
             %{
               sub: "service:" <> st.name,
               scope: st.scope,
               service_token_id: st.id,
               client_id: "service:" <> st.name,
               resource: Config.resource()
             }}

          :error ->
            {:error, :invalid_token}
        end
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] ->
        case String.trim(token) do
          "" -> {:error, :missing}
          t -> {:ok, t}
        end

      _ ->
        {:error, :missing}
    end
  end

  defp unauthorized(conn, error) do
    prm = Config.issuer() <> "/.well-known/oauth-protected-resource/mcp"

    challenge =
      case error do
        nil -> ~s(Bearer resource_metadata="#{prm}")
        err -> ~s(Bearer resource_metadata="#{prm}", error="#{err}")
      end

    body = if error, do: %{error: error}, else: %{error: "unauthorized"}

    conn
    |> put_resp_header("www-authenticate", challenge)
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(body))
    |> halt()
  end
end
