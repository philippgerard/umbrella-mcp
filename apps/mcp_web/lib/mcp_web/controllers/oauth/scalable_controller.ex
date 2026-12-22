defmodule McpWeb.OAuth.ScalableController do
  @moduledoc "Browser OAuth + PKCE loopback handoff for Scalable Capital's hosted MCP server."

  use McpWeb, :controller

  alias Mcp.Scalable.OAuth

  def start(conn, params) do
    if OAuth.verify_connect_key(params["k"] || "") == :ok do
      case OAuth.build_authorize_url() do
        {:ok, url} ->
          send_page(conn, 200, handoff_body(url), true)

        {:error, message} ->
          send_page(conn, 502, "Could not start authorization: #{esc(message)}")
      end
    else
      send_page(
        conn,
        403,
        "This connect link is invalid or has expired. Request a fresh Scalable connect URL."
      )
    end
  end

  def complete(conn, %{"callback_url" => callback_url}) do
    case OAuth.complete_callback_url(callback_url) do
      :ok ->
        send_page(conn, 200, success_body(), true)

      {:error, :authorization_denied} ->
        send_page(
          conn,
          400,
          "Authorization was not granted. Request a fresh connect link to retry."
        )

      {:error, :invalid_callback} ->
        send_invalid_callback_page(conn)

      {:error, {:exchange_failed, message}} ->
        send_page(
          conn,
          502,
          "Could not complete authorization: #{esc(message)}. Request a fresh connect link to retry."
        )
    end
  end

  def complete(conn, _params), do: send_invalid_callback_page(conn)

  # Keep an explicit, log-disabled guard ahead of the generic provider wildcard.
  # Legacy hosted callbacks must never exchange or consume query-string secrets.
  def legacy_callback(conn, _params) do
    send_page(
      conn,
      410,
      "Hosted Scalable callbacks are no longer accepted. Request a fresh Connect link and use its callback URL form."
    )
  end

  # Provider-derived error text reaches this function only after esc/1. The
  # handoff fragment likewise escapes its authorization URL and CSRF token.
  # sobelow_skip ["XSS.SendResp"]
  defp send_page(conn, status, message, html? \\ false) do
    inner = if html?, do: message, else: ~s(<p class="msg">#{message}</p>)

    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_content_type("text/html")
    |> send_resp(status, page(inner))
  end

  defp success_body do
    """
    <h1>Connected Scalable Capital</h1>
    <p class="msg ok">Your account is linked. Scalable portfolio and market-data reads are now available.</p>
    <p class="muted">You can close this tab. Call <code>scalable.status</code> to confirm the connection and <code>scalable.list_capabilities</code> to inspect the operations available to this account.</p>
    """
  end

  defp handoff_body(authorize_url) do
    csrf_token = Plug.CSRFProtection.get_csrf_token()

    """
    <h1>Connect Scalable Capital</h1>
    <p class="msg">Scalable uses a local callback for this authorization. Keep this page open while you finish the next steps.</p>
    <ol>
      <li><a class="button" href="#{esc(authorize_url)}" target="_blank" rel="noreferrer noopener">Open Scalable authorization</a></li>
      <li>Approve access in the new tab. The browser will then say it cannot connect to <code>127.0.0.1</code>; that is expected.</li>
      <li>Copy the complete URL from that tab's address bar, return here, and paste it below.</li>
    </ol>
    <form method="post" action="/oauth/scalable/complete" autocomplete="off">
      <input type="hidden" name="_csrf_token" value="#{esc(csrf_token)}">
      <label for="callback-url">Scalable callback URL</label>
      <input id="callback-url" name="callback_url" type="url" required maxlength="8192"
             autocomplete="off" autocapitalize="none" spellcheck="false"
             placeholder="http://127.0.0.1:49179/oauth/scalable/callback?…">
      <button type="submit">Complete connection</button>
    </form>
    <p class="muted">The callback is accepted once and is never displayed or fetched. If completion fails, request a fresh Connect link before retrying.</p>
    """
  end

  defp esc(value), do: value |> to_string() |> Plug.HTML.html_escape()

  defp send_invalid_callback_page(conn) do
    send_page(
      conn,
      400,
      "That callback URL is malformed, unknown, or expired. Request a fresh Scalable connect link."
    )
  end

  defp page(inner) do
    """
    <!DOCTYPE html>
    <html lang="en"><head>
      <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
      <title>MCP &middot; Scalable Capital</title>
      <style>
        body{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;background:#eceae1;color:#23261f;
             max-width:34rem;margin:14vh auto;padding:0 1.25rem;line-height:1.55}
        .card{background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:6px 6px 0 #d4cfc1;padding:1.6rem 1.8rem}
        h1{font-size:1.2rem;margin:0 0 .6rem}
        .msg{margin:.4rem 0}.ok{color:#1f7a3d;font-weight:700}.muted{color:#797d72;font-size:.86rem}
        ol{padding-left:1.35rem}li{margin:.8rem 0}form{display:grid;gap:.5rem;margin:1.2rem 0}
        label{font-weight:700}input{font:inherit;min-width:0;padding:.65rem;border:1.5px solid #23261f;border-radius:4px}
        button,.button{font:inherit;font-weight:700;color:#fbfaf5;background:#23261f;border:1.5px solid #23261f;
                       border-radius:4px;padding:.65rem .8rem;text-decoration:none;cursor:pointer;display:inline-block}
        code{background:#eceae1;padding:.05rem .3rem;border-radius:3px}
      </style>
    </head><body><div class="card">#{inner}</div></body></html>
    """
  end
end
