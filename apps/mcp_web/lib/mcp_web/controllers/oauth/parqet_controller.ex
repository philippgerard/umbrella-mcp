defmodule McpWeb.OAuth.ParqetController do
  @moduledoc """
  Browser handshake for the OUTBOUND Parqet Connect integration (the umbrella
  authorizing against Parqet). `/oauth/parqet/start` verifies an owner-minted
  connect-key, then redirects to Parqet with a PKCE challenge;
  `/oauth/parqet/callback` exchanges the code (with its stored verifier) for
  tokens. Distinct from `/oauth/:provider/*` (the health data sources) and from
  `/oauth/{authorize,token}` (this server's OWN OAuth provider).
  """
  use McpWeb, :controller

  alias Mcp.Parqet.Oauth

  def start(conn, params) do
    cond do
      not Oauth.configured?() ->
        send_page(
          conn,
          503,
          "Parqet Connect is not configured on this server yet (set PARQET_CLIENT_ID)."
        )

      Oauth.verify_connect_key(params["k"] || "") != :ok ->
        send_page(
          conn,
          403,
          "This connect link is invalid or has expired. Call parqet.connect_url again for a fresh one."
        )

      true ->
        redirect(conn, external: Oauth.build_authorize_url())
    end
  end

  def callback(conn, %{"error" => err}) do
    send_page(conn, 400, "Authorization was not granted (#{esc(err)}).")
  end

  def callback(conn, %{"code" => code, "state" => state}) when is_binary(code) and code != "" do
    case Oauth.exchange_code(code, state) do
      :ok ->
        send_page(conn, 200, success_body())

      {:error, msg} ->
        send_page(conn, 502, "Could not complete authorization: #{esc(msg)}")
    end
  end

  def callback(conn, _params) do
    send_page(conn, 400, "No authorization code was returned.")
  end

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp send_page(conn, status, message), do: send_page(conn, status, message, status == 200)

  defp send_page(conn, status, body_or_msg, is_html) do
    html = if is_html, do: page(body_or_msg), else: page(~s(<p class="msg">#{body_or_msg}</p>))

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, html)
  end

  defp success_body do
    ~s"""
    <h1>Connected Parqet</h1>
    <p class="msg ok">Your Parqet account is now linked. Live net worth, remote portfolio reads, and push-sync are enabled.</p>
    <p class="muted">You can close this tab. Back in your client, call <code>parqet.status</code> to confirm, then <code>net_worth</code>.</p>
    """
  end

  defp esc(v), do: v |> to_string() |> Plug.HTML.html_escape()

  defp page(inner) do
    """
    <!DOCTYPE html>
    <html lang="en"><head>
      <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
      <title>MCP &middot; Parqet</title>
      <style>
        body{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;background:#eceae1;color:#23261f;
             max-width:34rem;margin:14vh auto;padding:0 1.25rem;line-height:1.55}
        .card{background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:6px 6px 0 #d4cfc1;padding:1.6rem 1.8rem}
        h1{font-size:1.2rem;margin:0 0 .6rem}
        .msg{margin:.4rem 0}.ok{color:#1f7a3d;font-weight:700}.muted{color:#797d72;font-size:.86rem}
        code{background:#eceae1;padding:.05rem .3rem;border-radius:3px}
      </style>
    </head><body><div class="card">#{inner}</div></body></html>
    """
  end
end
