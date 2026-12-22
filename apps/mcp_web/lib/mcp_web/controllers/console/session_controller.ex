defmodule McpWeb.Console.SessionController do
  @moduledoc """
  Owner login for the Console. Two equivalent factors establish the session
  (`:console_authed`): the owner password, or a **passkey** (WebAuthn assertion
  against an enrolled credential, §13a). Passkey login is offered only when a
  credential is enrolled (`/security`); it reuses `Mcp.Webauthn` (the same library
  the §13.5 approval ceremony uses). Note the sensitive-action approval step-up is
  separate and still requires a FRESH per-action passkey ceremony — logging in
  with a passkey does not pre-authorize sensitive tools.
  """
  use McpWeb, :controller

  alias Mcp.Auth
  alias Mcp.Security.StepUpChallenges
  alias Mcp.Webauthn
  alias McpWeb.Console.InspectorAccess

  @passkey_login_purpose :console_login

  def new(conn, _params) do
    if get_session(conn, :console_authed),
      do: redirect_to_return(conn),
      else: render_login(conn, nil)
  end

  def create(conn, %{"password" => password}) do
    ip = McpWeb.Plugs.RateLimit.client_ip(conn)

    case Mcp.Security.RateLimiter.locked?(:owner_password, ip) do
      {:locked, retry} ->
        render_login(conn, "Too many failed attempts. Try again in #{retry}s.")

      :ok ->
        # Global tarpit (IP-rotation defense): a no-op until the aggregate failure
        # rate is high, then an escalating delay on every attempt.
        Mcp.Security.RateLimiter.tarpit(:owner_password)

        if Auth.verify_owner(password) do
          Mcp.Security.RateLimiter.clear(:owner_password, ip)

          conn
          |> configure_session(renew: true)
          |> put_session(:console_authed, true)
          |> InspectorAccess.rotate_console_session_id()
          |> redirect_to_return()
        else
          Mcp.Security.RateLimiter.record_failure(:owner_password, ip)
          render_login(conn, "Incorrect password.")
        end
    end
  end

  def create(conn, _params), do: render_login(conn, "Password required.")

  @doc "Consume and verify the single-use passkey challenge issued by new/2."
  def passkey(conn, params) do
    assertion = %{
      credential_id: params["credential_id"],
      authenticator_data: params["authenticator_data"],
      signature: params["signature"],
      client_data_json: params["client_data_json"]
    }

    with {:ok, issued} <- consume_login_challenge(conn),
         challenge = Webauthn.authentication_challenge(issued.challenge),
         {:ok, _verified} <- Webauthn.verify_assertion(assertion, challenge) do
      conn
      |> configure_session(renew: true)
      |> put_session(:console_authed, true)
      |> InspectorAccess.rotate_console_session_id()
      |> redirect_to_return()
    else
      _ -> render_login(conn, "Passkey sign-in failed. Try again or use your password.")
    end
  end

  def delete(conn, _params) do
    conn
    |> InspectorAccess.revoke_console_session()
    |> configure_session(drop: true)
    |> redirect(to: "/login")
  end

  def home(conn, _params), do: redirect(conn, to: "/dashboard")

  defp redirect_to_return(conn) do
    path = safe_return_path(get_session(conn, :console_return_to))

    conn
    |> delete_session(:console_return_to)
    |> redirect(to: path)
  end

  defp safe_return_path("/" <> rest = path) do
    if String.starts_with?(rest, "/") or String.contains?(path, ["\r", "\n"]),
      do: "/",
      else: path
  end

  defp safe_return_path(_path), do: "/"

  defp consume_login_challenge(conn) do
    case get_session(conn, :console_session_id) do
      session_id when is_binary(session_id) ->
        StepUpChallenges.consume(session_id, @passkey_login_purpose)

      _ ->
        {:error, :not_found}
    end
  end

  # Mint a fresh assertion challenge for this page load in the server-side,
  # atomically consumed challenge store. The signed session carries only its
  # random binding id. Without an enrolled credential the passkey UI is omitted.
  defp render_login(conn, error_msg) do
    csrf = Plug.CSRFProtection.get_csrf_token()
    {conn, passkey_html} = passkey_section(conn, csrf, conn.assigns[:csp_nonce])

    error_html =
      if error_msg, do: ~s(<p class="err">#{Plug.HTML.html_escape(error_msg)}</p>), else: ""

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("text/html")
    |> send_resp(if(error_msg, do: 401, else: 200), page(csrf, error_html, passkey_html))
  end

  defp passkey_section(conn, csrf, nonce) do
    if Webauthn.enrolled?() do
      {conn, session_id} = InspectorAccess.ensure_console_session_id(conn)

      case StepUpChallenges.issue(session_id, @passkey_login_purpose) do
        {:ok, issued} ->
          challenge = Webauthn.authentication_challenge(issued.challenge)
          opts = Webauthn.assertion_options(challenge)
          {conn, passkey_html(Jason.encode!(opts, escape: :html_safe), csrf, nonce)}

        {:error, _reason} ->
          {conn, passkey_unavailable_html()}
      end
    else
      invalidate_login_challenge(conn)
      {conn, ""}
    end
  end

  defp invalidate_login_challenge(conn) do
    case get_session(conn, :console_session_id) do
      session_id when is_binary(session_id) ->
        StepUpChallenges.invalidate(session_id, @passkey_login_purpose)

      _ ->
        :ok
    end
  end

  defp passkey_html(opts_json, csrf, nonce) do
    """
    <div class="or">or</div>
    <button id="passkey-btn" type="button" class="secondary">Sign in with a passkey</button>
    <p id="passkey-err" class="err" role="alert" style="display:none"></p>
    <form id="passkey-form" method="post" action="/login/passkey" style="display:none">
      <input type="hidden" name="_csrf_token" value="#{Plug.HTML.html_escape(csrf)}">
      <input type="hidden" name="credential_id" id="pk-cred">
      <input type="hidden" name="authenticator_data" id="pk-auth">
      <input type="hidden" name="signature" id="pk-sig">
      <input type="hidden" name="client_data_json" id="pk-cdj">
    </form>
    <script nonce="#{nonce}">
    (function () {
      var opts = #{opts_json};
      var toBuf = function (s) {
        s = s.replace(/-/g, "+").replace(/_/g, "/");
        var pad = s.length % 4; if (pad) s += "=".repeat(4 - pad);
        var bin = atob(s), arr = new Uint8Array(bin.length);
        for (var i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i);
        return arr.buffer;
      };
      var toB64 = function (buf) {
        var b = new Uint8Array(buf), s = "";
        for (var i = 0; i < b.length; i++) s += String.fromCharCode(b[i]);
        return btoa(s).replace(/\\+/g, "-").replace(/\\//g, "_").replace(/=+$/, "");
      };
      var btn = document.getElementById("passkey-btn");
      var err = document.getElementById("passkey-err");
      btn.addEventListener("click", async function () {
        err.style.display = "none";
        if (!window.PublicKeyCredential) {
          err.textContent = "This browser has no WebAuthn support."; err.style.display = "block"; return;
        }
        try {
          var pk = {
            challenge: toBuf(opts.challenge),
            rpId: opts.rpId,
            userVerification: opts.userVerification,
            timeout: opts.timeout,
            allowCredentials: (opts.allowCredentials || []).map(function (c) { return {type: "public-key", id: toBuf(c.id)}; })
          };
          var cred = await navigator.credentials.get({publicKey: pk});
          document.getElementById("pk-cred").value = toB64(cred.rawId);
          document.getElementById("pk-auth").value = toB64(cred.response.authenticatorData);
          document.getElementById("pk-sig").value = toB64(cred.response.signature);
          document.getElementById("pk-cdj").value = toB64(cred.response.clientDataJSON);
          document.getElementById("passkey-form").submit();
        } catch (e) {
          err.textContent = (e && e.message) || String(e); err.style.display = "block";
        }
      });
    })();
    </script>
    """
  end

  defp passkey_unavailable_html do
    """
    <div class="or">or</div>
    <p id="passkey-unavailable" class="notice" role="status">
      Passkey sign-in is temporarily unavailable. Use your password.
    </p>
    """
  end

  defp page(csrf, error_html, passkey_html) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · login</title>
      <link rel="preconnect" href="https://fonts.googleapis.com">
      <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
      <link href="https://fonts.googleapis.com/css2?family=JetBrains+Mono:ital,wght@0,400;0,500;0,700;0,800;1,400&display=swap" rel="stylesheet">
      <style>
        *{box-sizing:border-box}
        html,body{margin:0;padding:0}
        ::selection{background:#1f7a3d;color:#f4f2ea}
        body{
          min-height:100vh;background:#eceae1;color:#23261f;
          font-family:'JetBrains Mono',ui-monospace,monospace;
          background-image:linear-gradient(#0000000a 1px,transparent 1px),linear-gradient(90deg,#0000000a 1px,transparent 1px);
          background-size:22px 22px;
          display:flex;align-items:flex-start;justify-content:center;padding:14vh 1rem 2rem;
        }
        .card{width:460px;max-width:92vw;background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:7px 7px 0 #d4cfc1;overflow:hidden}
        .bar{display:flex;align-items:center;gap:7px;padding:8px 12px;border-bottom:1.5px solid #23261f;background:#e7e4d9}
        .dot{width:11px;height:11px;border-radius:50%;border:1px solid #00000022}
        .dot.r{background:#d24b3a}.dot.y{background:#e3a82b}.dot.g{background:#1f7a3d}
        .bar .t{margin-left:8px;font-size:12px;color:#5f6359}
        .body{padding:26px 26px 30px}
        .ssh{font-size:12.5px;color:#1f7a3d;margin-bottom:4px}
        .last{font-size:12.5px;color:#5f6359;margin-bottom:18px}
        h1{font-size:20px;font-weight:800;margin:0 0 3px;letter-spacing:-0.01em}
        .sub{font-size:12px;color:#5f6359;margin-bottom:22px}
        label{display:block;font-size:12px;color:#5f6359;margin-bottom:7px}
        .field{display:flex;align-items:center;border:1.5px solid #23261f;border-radius:6px;background:#fff;padding:0 12px;margin-bottom:18px}
        .field:focus-within{border-color:#1f7a3d;box-shadow:0 0 0 2px #1f7a3d33}
        .field .s{color:#1f7a3d;font-size:14px;margin-right:8px}
        .field input{flex:1;border:none;background:transparent;padding:12px 0;color:#23261f;font-family:'JetBrains Mono',monospace;font-size:14px;outline:none}
        input::placeholder{color:#65685d}
        button{width:100%;background:#1f7a3d;border:1.5px solid #23261f;border-radius:6px;padding:12px;color:#f4f2ea;font:700 13.5px 'JetBrains Mono',monospace;cursor:pointer;box-shadow:3px 3px 0 #14512a}
        button:hover{transform:translate(1px,1px);box-shadow:2px 2px 0 #14512a}
        button.secondary{background:transparent;color:#23261f;box-shadow:none;border:1.5px solid #23261f}
        button.secondary:hover{transform:none;background:#e9e5da}
        .foot{margin-top:16px;font-size:10.5px;color:#65685d}
        .err{color:#a8392b;font-weight:700;font-size:12px;margin:0 0 14px;background:#f1d6d0;border:1.5px solid #a8392b55;border-radius:6px;padding:8px 11px}
        .notice{color:#5f6359;font-size:12px;margin:0;background:#e7e4d9;border:1.5px solid #23261f33;border-radius:6px;padding:8px 11px}
        .or{text-align:center;color:#65685d;margin:16px 0 12px;font-size:11px}
        @media (prefers-reduced-motion:reduce){button:hover{transform:none}}
      </style>
    </head>
    <body>
      <div class="card">
        <div class="bar">
          <span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
          <span class="t">owner@mcp-console: ~/auth</span>
        </div>
        <div class="body">
          <div class="ssh">$ ssh owner@console.&lt;tailnet&gt;.ts.net</div>
          <div class="last">authenticating over the tailnet</div>
          <h1>mcp-console</h1>
          <div class="sub">authenticate to acquire owner session</div>
          #{error_html}
          <form method="post" action="/login">
            <input type="hidden" name="_csrf_token" value="#{Plug.HTML.html_escape(csrf)}">
            <label for="password">owner_password:</label>
            <div class="field">
              <span class="s">$</span>
              <input id="password" name="password" type="password" autocomplete="current-password" autofocus required>
            </div>
            <button type="submit">&rsaquo; authenticate</button>
          </form>
          #{passkey_html}
          <div class="foot">webauthn fallback available · phoenix framework</div>
        </div>
      </div>
    </body>
    </html>
    """
  end
end
