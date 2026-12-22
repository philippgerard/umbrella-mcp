defmodule McpWeb.Console.SecretRevealController do
  @moduledoc """
  One-use delivery boundary for the stored Beeper ingest token.

  The route is Console-authenticated, CSRF-protected, and configured with
  `log: false`. It redeems value-free server authority before decrypting the
  exact reviewed secret revision, then returns the bytes with no-store headers.
  All failures use the same empty response. Only the exact request, Console
  session, and origin-delivered redemption capability consume a matching grant.
  """
  use McpWeb, :controller

  alias Mcp.Security.SecretRevealGrants

  def redeem(conn, %{
        "request_id" => request_id,
        "redemption_capability" => redemption_capability
      })
      when is_binary(request_id) and is_binary(redemption_capability) do
    with console_session_id when is_binary(console_session_id) <-
           get_session(conn, :console_session_id),
         {:ok, grant} <-
           SecretRevealGrants.redeem(
             request_id,
             console_session_id,
             redemption_capability
           ),
         {:ok, value} <-
           Mcp.Secrets.reveal_if_revision(
             grant.context,
             grant.key,
             grant.expected_revision
           ),
         true <- is_binary(value),
         %{} <-
           Mcp.Approvals.console_audit(
             "console:#{Mcp.Auth.Config.owner_username()}",
             "secret_reveal_redeemed",
             "#{grant.context}.#{grant.key}"
           ) do
      conn
      |> no_store()
      |> put_resp_content_type("text/plain", "utf-8")
      |> send_resp(200, value)
    else
      _ -> unavailable(conn)
    end
  rescue
    _ -> unavailable(conn)
  catch
    _, _ -> unavailable(conn)
  end

  def redeem(conn, _params), do: unavailable(conn)

  defp unavailable(conn) do
    conn
    |> no_store()
    |> put_resp_content_type("text/plain", "utf-8")
    |> send_resp(404, "")
  end

  defp no_store(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store, max-age=0")
    |> put_resp_header("pragma", "no-cache")
    |> put_resp_header("x-content-type-options", "nosniff")
  end
end
