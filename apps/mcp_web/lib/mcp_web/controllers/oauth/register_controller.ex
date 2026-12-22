defmodule McpWeb.OAuth.RegisterController do
  @moduledoc "RFC 7591 Dynamic Client Registration."
  use McpWeb, :controller

  alias Mcp.Auth
  alias Mcp.Auth.Client

  @registration_retry_after_seconds 3_600
  @storage_busy_retry_after_seconds 5

  def create(conn, params) do
    case Auth.register_client(params) do
      {:ok, %Client{} = client} ->
        response =
          %{
            "client_id" => client.client_id,
            "client_id_issued_at" => client.client_id_issued_at,
            "redirect_uris" => Auth.client_redirect_uris(client),
            "grant_types" => Jason.decode!(client.grant_types || "[]"),
            "response_types" => ["code"],
            "token_endpoint_auth_method" => client.token_endpoint_auth_method
          }
          |> put_optional("client_name", client.client_name)
          |> put_optional("scope", client.scope)

        conn
        |> put_status(:created)
        |> json(response)

      {:error, :invalid_redirect_uri} ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          "error" => "invalid_redirect_uri",
          "error_description" =>
            "redirect_uris is required and must contain https (or loopback http) URIs"
        })

      {:error, :registration_capacity} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(@registration_retry_after_seconds))
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:service_unavailable)
        |> json(%{"error" => "temporarily_unavailable"})

      {:error, :storage_busy} ->
        # Write contention on auth.db, not a defect in the submitted metadata.
        # Answering 400 here would blame the client for a condition that clears
        # on its own, so this mirrors the capacity response with a short retry
        # window instead.
        conn
        |> put_resp_header("retry-after", Integer.to_string(@storage_busy_retry_after_seconds))
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:service_unavailable)
        |> json(%{"error" => "temporarily_unavailable"})

      {:error, _} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_client_metadata"})
    end
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)
end
