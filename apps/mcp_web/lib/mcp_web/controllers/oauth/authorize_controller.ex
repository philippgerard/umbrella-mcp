defmodule McpWeb.OAuth.AuthorizeController do
  @moduledoc """
  Public OAuth authorization entry point.

  This endpoint validates and stages protocol parameters, then hands the browser
  to the private Console using only a high-entropy opaque request id. It never
  renders consent, accepts an authentication factor, or issues an authorization
  code on the public origin.
  """
  use McpWeb, :controller

  alias Mcp.Auth.AuthorizationRequests
  alias McpWeb.OAuth.RedirectUri

  def show(conn, params), do: stage_and_handoff(conn, params)
  def create(conn, params), do: stage_and_handoff(conn, params)

  defp stage_and_handoff(conn, params) do
    case AuthorizationRequests.stage(params) do
      {:ok, request} ->
        conn
        |> private_response()
        |> redirect(external: console_authorization_url(request.id))

      {:error, :bad_request, message} ->
        bad_request(conn, message)

      {:error, :redirect, redirect_uri, error, state} ->
        conn
        |> private_response()
        |> redirect(external: RedirectUri.error(redirect_uri, error, state))

      {:error, :capacity} ->
        conn
        |> private_response()
        |> put_status(:service_unavailable)
        |> json(%{"error" => "temporarily_unavailable"})

      {:error, _reason} ->
        conn
        |> private_response()
        |> put_status(:service_unavailable)
        |> json(%{"error" => "temporarily_unavailable"})
    end
  end

  defp console_authorization_url(id) do
    String.trim_trailing(Mcp.Approvals.console_origin(), "/") <> "/oauth/authorize/" <> id
  end

  defp bad_request(conn, message) do
    conn
    |> private_response()
    |> put_status(:bad_request)
    |> json(%{"error" => "invalid_request", "error_description" => message})
  end

  defp private_response(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
  end
end
