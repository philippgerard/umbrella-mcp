defmodule McpWeb.Plugs.Csp do
  @moduledoc """
  Per-request Content-Security-Policy + nonce for browser-rendered surfaces.

  Sets a fresh nonce in `conn.assigns[:csp_nonce]` — consumed by the root layout's
  inline theme script, the login and OAuth-consent passkey scripts, and LiveDashboard —
  and emits a restrictive CSP. The key guarantee: script execution is limited to
  same-origin files plus that per-request nonce, so attacker-controlled tool data
  rendered in the Console (e.g. the Requests view's JSON highlighter) or public
  OAuth pages can never execute as script, even if an escaping path regresses.

  Inline STYLE stays allowed (`'unsafe-inline'`) — the brutalist UI uses many
  inline `style=` attributes — and fonts load from Google Fonts. `frame-ancestors
  'none'` blocks framing (clickjacking) beyond the existing `X-Frame-Options`.
  """
  import Plug.Conn

  # Everything except script-src, which is built per request with the nonce.
  @static_directives [
    "default-src 'self'",
    "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
    "font-src 'self' https://fonts.gstatic.com",
    "img-src 'self' data:",
    "connect-src 'self'",
    "frame-ancestors 'none'",
    "base-uri 'none'",
    "object-src 'none'",
    "form-action 'self'"
  ]

  def init(opts), do: opts

  def call(conn, _opts) do
    nonce = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
    csp = Enum.join(["script-src 'self' 'nonce-#{nonce}'" | @static_directives], "; ")

    conn
    |> assign(:csp_nonce, nonce)
    |> put_resp_header("content-security-policy", csp)
  end
end
