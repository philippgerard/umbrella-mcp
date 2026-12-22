defmodule McpWeb.Console.OAuthAuthorizationController do
  @moduledoc """
  Tailnet-only OAuth consent and fresh-authentication ceremony.

  The browser carries only the opaque request id. All OAuth parameters and the
  selected scope set are read from the server-side authorization-request row.
  """
  use McpWeb, :controller

  alias Mcp.Auth.AuthorizationRequests
  alias Mcp.Auth.Config
  alias Mcp.Security.RateLimiter
  alias Mcp.Webauthn
  alias McpWeb.OAuth.RedirectUri

  def show(conn, %{"id" => id}) do
    case AuthorizationRequests.get(id) do
      {:ok, request} -> render_selection(conn, request, nil, 200)
      {:error, _reason} -> render_unavailable(conn)
    end
  end

  def prepare(conn, %{"id" => id} = params) do
    case AuthorizationRequests.prepare_passkey(id, params["grant_scopes"]) do
      {:ok, request} ->
        render_passkey(conn, request, nil, 200)

      {:error, :passkey_unavailable} ->
        render_current_selection(
          conn,
          id,
          "This request requires a passkey, but no enrolled passkey is available.",
          403
        )

      {:error, _reason} ->
        render_unavailable(conn)
    end
  end

  def passkey(conn, %{"id" => id} = params) do
    case assertion_from(params) do
      {:ok, assertion} -> verify_passkey(conn, id, assertion)
      {:error, _reason} -> retry_passkey(conn, id, failure_message(), 401)
    end
  end

  def password(conn, %{"id" => id} = params) do
    with {:ok, request} <- AuthorizationRequests.get(id),
         false <- AuthorizationRequests.passkey_required?(request) do
      verify_password(conn, request, params)
    else
      true ->
        render_current_selection(
          conn,
          id,
          "A passkey is enrolled, so owner-password fallback is disabled for this request.",
          403
        )

      {:error, _reason} ->
        render_unavailable(conn)
    end
  end

  def deny(conn, %{"id" => id}) do
    case AuthorizationRequests.deny(id) do
      {:ok, request} ->
        browser_handoff(
          conn,
          RedirectUri.error(request.redirect_uri, "access_denied", request.state),
          "Authorization denied",
          "The connection was not authorized. Returning to the OAuth client."
        )

      {:error, _reason} ->
        render_unavailable(conn)
    end
  end

  defp verify_passkey(conn, id, assertion) do
    case AuthorizationRequests.confirm_passkey(id, assertion) do
      {:ok, result} ->
        audit("oauth_connection_authorized_passkey", result.request)
        success_handoff(conn, result)

      {:error, reason}
      when reason in [:invalid_assertion, :challenge_expired, :not_prepared] ->
        retry_passkey(conn, id, failure_message(), 401)

      {:error, :passkey_unavailable} ->
        render_current_selection(
          conn,
          id,
          "This request requires a passkey, but no enrolled passkey is available.",
          403
        )

      {:error, _reason} ->
        render_unavailable(conn)
    end
  end

  defp verify_password(conn, request, params) do
    ip = McpWeb.Plugs.RateLimit.client_ip(conn)

    case RateLimiter.locked?(:owner_password, ip) do
      {:locked, retry_after} ->
        render_selection(
          conn,
          request,
          "Too many failed attempts. Try again in #{retry_after}s.",
          429
        )

      :ok ->
        RateLimiter.tarpit(:owner_password)

        case AuthorizationRequests.confirm_password(
               request.id,
               params["password"],
               params["grant_scopes"]
             ) do
          {:ok, result} ->
            RateLimiter.clear(:owner_password, ip)
            audit("oauth_connection_authorized_password", result.request)
            success_handoff(conn, result)

          {:error, :invalid_password} ->
            RateLimiter.record_failure(:owner_password, ip)
            render_current_selection(conn, request.id, "Incorrect password.", 401)

          {:error, :passkey_required} ->
            render_current_selection(
              conn,
              request.id,
              "A passkey is enrolled, so owner-password fallback is disabled for this request.",
              403
            )

          {:error, _reason} ->
            render_unavailable(conn)
        end
    end
  end

  defp retry_passkey(conn, id, message, status) do
    with {:ok, request} <- AuthorizationRequests.get(id),
         {:ok, prepared} <-
           AuthorizationRequests.prepare_passkey(id, split_scopes(request.selected_scope)) do
      render_passkey(conn, prepared, message, status)
    else
      {:error, :passkey_unavailable} ->
        render_current_selection(conn, id, message, 403)

      {:error, _reason} ->
        render_unavailable(conn)
    end
  end

  defp render_current_selection(conn, id, message, status) do
    case AuthorizationRequests.get(id) do
      {:ok, request} -> render_selection(conn, request, message, status)
      {:error, _reason} -> render_unavailable(conn)
    end
  end

  defp success_handoff(conn, result) do
    request = result.request

    browser_handoff(
      conn,
      RedirectUri.success(request.redirect_uri, result.code, request.state),
      "Authorization complete",
      "The reviewed grant was authorized. Returning to the OAuth client."
    )
  end

  defp audit(action, request) do
    target =
      Jason.encode!(%{
        "client_id" => request.client_id,
        "redirect_uri" => request.redirect_uri,
        "requested_scope" => request.requested_scope || "",
        "granted_scope" => request.selected_scope || "",
        "credential_id" => request.credential_id
      })

    Mcp.Approvals.console_audit(Config.owner_username(), action, target)
  end

  defp assertion_from(params) do
    assertion = %{
      credential_id: params["credential_id"],
      authenticator_data: params["authenticator_data"],
      signature: params["signature"],
      client_data_json: params["client_data_json"]
    }

    if Enum.all?(assertion, fn {_key, value} -> is_binary(value) and value != "" end) do
      {:ok, assertion}
    else
      {:error, :invalid_assertion}
    end
  end

  defp render_selection(conn, request, error, status) do
    csrf = Plug.CSRFProtection.get_csrf_token()
    passkey_required = AuthorizationRequests.passkey_required?(request)
    passkey_available = Webauthn.enrolled?()
    error_html = error_html(error)
    nonce = conn.assigns[:csp_nonce]

    approval =
      approval_form(request, csrf, passkey_required, passkey_available)

    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · authorize</title>
      #{base_style()}
    </head>
    <body>
      <main class="card" aria-labelledby="oauth-title">
        <p class="prompt">owner@mcp-console:~/authorize $ review</p>
        <h1 id="oauth-title">Authorize connection</h1>
        <p class="sub">Approval is available only on the private Console origin.</p>
        #{error_html}
        #{request_details(request)}
        #{approval}
        #{deny_form(request, csrf)}
      </main>
      #{scope_preset_script(nonce)}
    </body>
    </html>
    """

    send_html(conn, status, body)
  end

  defp approval_form(request, csrf, passkey_required, passkey_available) do
    cond do
      passkey_required and not passkey_available ->
        """
        <p class="notice danger">This request is pinned to passkey authentication. Recover or enroll a passkey, then start a new OAuth connection.</p>
        <button class="ghost full" type="submit" form="oauth-deny-form">Deny</button>
        """

      true ->
        action =
          if passkey_required,
            do: "/oauth/authorize/#{esc(request.id)}/prepare",
            else: "/oauth/authorize/#{esc(request.id)}/password"

        factor =
          if passkey_required do
            """
            <p class="notice">A passkey is enrolled. A fresh user-verified assertion is required; the owner password cannot be used.</p>
            """
          else
            """
            <label class="password-label" for="oauth-owner-password">owner_password:</label>
            <div class="field"><span>$</span><input id="oauth-owner-password" name="password" type="password" autocomplete="current-password" required></div>
            <p class="notice">No passkey is enrolled, so the owner password is the bootstrap factor for this connection.</p>
            """
          end

        button_text = if passkey_required, do: "Continue to passkey", else: "Authorize"

        scope_hint =
          if passkey_required do
            "Select only what this client needs. This fresh passkey confirmation authorizes the complete selected scope set, including sensitive scopes."
          else
            "Select only what this client needs. Sensitive scopes require an enrolled passkey and are unavailable during password bootstrap."
          end

        """
        <form id="oauth-approval-form" method="post" action="#{action}">
          <input type="hidden" name="_csrf_token" value="#{esc(csrf)}">
          <h2>Grant scopes</h2>
          <p class="hint">#{scope_hint}</p>
          <div class="scope-presets" role="group" aria-label="Scope selection presets">
            <span class="scope-presets-label">select:</span>
            <button id="oauth-select-all-read" class="ghost" type="button" aria-controls="oauth-scope-list">all read</button>
            <button id="oauth-select-all-write" class="ghost" type="button" aria-controls="oauth-scope-list" title="Add every enabled non-read scope, including write, log, send, and trade">all write</button>
            <button id="oauth-select-all" class="ghost" type="button" aria-controls="oauth-scope-list">all</button>
            <span id="oauth-scope-selection-status" class="scope-selection-status" role="status" aria-live="polite">0 selected</span>
          </div>
          #{scope_section(request, passkey_required)}
          #{factor}
          <div class="actions">
            <button class="ghost" type="submit" form="oauth-deny-form">Deny</button>
            <button id="oauth-approve-button" class="primary" type="submit">#{button_text}</button>
          </div>
        </form>
        """
    end
  end

  defp render_passkey(conn, request, error, status) do
    challenge = Webauthn.authentication_challenge(request.challenge)
    options = Webauthn.assertion_options(challenge)
    options_json = Jason.encode!(options, escape: :html_safe)
    csrf = Plug.CSRFProtection.get_csrf_token()
    nonce = conn.assigns[:csp_nonce]

    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · confirm authorization</title>
      #{base_style()}
    </head>
    <body>
      <main class="card" aria-labelledby="oauth-title">
        <p class="prompt">owner@mcp-console:~/authorize $ step-up</p>
        <h1 id="oauth-title">Confirm exact grant</h1>
        <p class="sub">This fresh passkey ceremony is bound to the staged request and selected scopes.</p>
        #{error_html(error)}
        #{request_details(request)}
        <h2>Selected scopes</h2>
        <div id="oauth-selected-scopes" class="selected">#{selected_scope_html(request.selected_scope)}</div>
        <p class="notice">No Console session or previous passkey login can satisfy this step. Confirm this exact grant now.</p>
        <div class="actions">
          <button class="ghost" type="submit" form="oauth-deny-form">Deny</button>
          <button id="oauth-passkey-button" class="primary" type="button">Verify passkey and authorize</button>
        </div>
        <p id="oauth-passkey-browser-error" class="error" role="alert" hidden></p>
        <form id="oauth-passkey-form" method="post" action="/oauth/authorize/#{esc(request.id)}/passkey" hidden>
          <input type="hidden" name="_csrf_token" value="#{esc(csrf)}">
          <input type="hidden" name="credential_id" id="oauth-pk-credential">
          <input type="hidden" name="authenticator_data" id="oauth-pk-authenticator">
          <input type="hidden" name="signature" id="oauth-pk-signature">
          <input type="hidden" name="client_data_json" id="oauth-pk-client-data">
        </form>
        #{deny_form(request, csrf)}
      </main>
      <script nonce="#{nonce}">
      (function () {
        var opts = #{options_json};
        var button = document.getElementById("oauth-passkey-button");
        var browserError = document.getElementById("oauth-passkey-browser-error");
        var toBuffer = function (value) {
          value = value.replace(/-/g, "+").replace(/_/g, "/");
          var pad = value.length % 4; if (pad) value += "=".repeat(4 - pad);
          var bytes = atob(value), result = new Uint8Array(bytes.length);
          for (var i = 0; i < bytes.length; i++) result[i] = bytes.charCodeAt(i);
          return result.buffer;
        };
        var toBase64 = function (buffer) {
          var bytes = new Uint8Array(buffer), value = "";
          for (var i = 0; i < bytes.length; i++) value += String.fromCharCode(bytes[i]);
          return btoa(value).replace(/\\+/g, "-").replace(/\\//g, "_").replace(/=+$/, "");
        };
        var inFlight = false;
        button.addEventListener("click", async function () {
          if (inFlight) return;
          inFlight = true;
          button.disabled = true;
          button.setAttribute("aria-busy", "true");
          button.textContent = "Waiting for passkey…";
          browserError.hidden = true;
          if (!window.PublicKeyCredential) {
            browserError.textContent = "This browser does not support WebAuthn.";
            browserError.hidden = false;
            inFlight = false;
            button.disabled = false;
            button.removeAttribute("aria-busy");
            button.textContent = "Verify passkey and authorize";
            return;
          }
          try {
            var publicKey = {
              challenge: toBuffer(opts.challenge),
              rpId: opts.rpId,
              userVerification: opts.userVerification,
              timeout: opts.timeout,
              allowCredentials: (opts.allowCredentials || []).map(function (credential) {
                return {type: "public-key", id: toBuffer(credential.id)};
              })
            };
            var credential = await navigator.credentials.get({publicKey: publicKey});
            document.getElementById("oauth-pk-credential").value = toBase64(credential.rawId);
            document.getElementById("oauth-pk-authenticator").value = toBase64(credential.response.authenticatorData);
            document.getElementById("oauth-pk-signature").value = toBase64(credential.response.signature);
            document.getElementById("oauth-pk-client-data").value = toBase64(credential.response.clientDataJSON);
            document.getElementById("oauth-passkey-form").submit();
          } catch (error) {
            browserError.textContent = (error && error.message) || String(error);
            browserError.hidden = false;
            inFlight = false;
            button.disabled = false;
            button.removeAttribute("aria-busy");
            button.textContent = "Verify passkey and authorize";
          }
        });
      })();
      </script>
    </body>
    </html>
    """

    send_html(conn, status, body)
  end

  defp request_details(request) do
    label = request.client_name || request.client_id
    requested = request.requested_scope || "(none specified)"

    """
    <dl>
      <dt>client</dt><dd><code>#{esc(label)}</code></dd>
      <dt>client id</dt><dd><code>#{esc(request.client_id)}</code></dd>
      <dt>redirect</dt><dd><code>#{esc(request.redirect_uri)}</code></dd>
      <dt>requested scopes</dt><dd><code>#{esc(requested)}</code></dd>
    </dl>
    """
  end

  defp deny_form(request, csrf) do
    """
    <form id="oauth-deny-form" method="post" action="/oauth/authorize/#{esc(request.id)}/deny" hidden>
      <input type="hidden" name="_csrf_token" value="#{esc(csrf)}">
    </form>
    """
  end

  defp scope_section(request, allow_sensitive?) do
    requested =
      (request.requested_scope || "")
      |> String.split([" ", ","], trim: true)
      |> MapSet.new()

    groups =
      Config.scopes_supported()
      |> Enum.group_by(fn scope -> scope |> String.split(":", parts: 2) |> List.first() end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("\n", fn {context, scopes} ->
        controls =
          Enum.map_join(scopes, "", fn scope ->
            scope_control(scope, MapSet.member?(requested, scope), allow_sensitive?)
          end)

        ~s(<div class="scope-group"><span class="context">#{esc(context)}/</span>#{controls}</div>)
      end)

    ~s(<div id="oauth-scope-list">#{groups}</div>)
  end

  defp scope_control(scope, requested?, allow_sensitive?) do
    sensitive = Config.sensitive_scope?(scope)
    suffix = scope |> String.split(":", parts: 2) |> List.last()
    scope_class = if suffix == "read", do: "read", else: "write"

    requested_tag =
      if requested?, do: ~s( <span class="tag requested">requested</span>), else: ""

    sensitive_tag =
      cond do
        sensitive and allow_sensitive? ->
          ~s( <span class="tag sensitive">passkey protected</span>)

        sensitive ->
          ~s( <span class="tag sensitive">requires passkey</span>)

        true ->
          ""
      end

    disabled = if sensitive and not allow_sensitive?, do: " disabled", else: ""
    class = if sensitive and not allow_sensitive?, do: "scope locked", else: "scope"

    ~s(<label class="#{class}"><input type="checkbox" name="grant_scopes[]" data-scope-class="#{scope_class}" value="#{esc(scope)}"#{disabled}> <code>#{esc(suffix)}</code>#{requested_tag}#{sensitive_tag}</label>)
  end

  defp scope_preset_script(nonce) do
    """
    <script nonce="#{nonce}">
    (function () {
      var form = document.getElementById("oauth-approval-form");
      if (!form) return;

      var scopeInputs = form.querySelectorAll('input[name="grant_scopes[]"]');
      var status = document.getElementById("oauth-scope-selection-status");

      var enabledInputs = function () {
        return Array.prototype.filter.call(scopeInputs, function (node) {
          return !node.disabled;
        });
      };

      var updateStatus = function (message) {
        var selected = enabledInputs().filter(function (node) { return node.checked; }).length;
        status.textContent = message + " · " + selected + " selected";
      };

      var addScopes = function (predicate, message) {
        Array.prototype.forEach.call(enabledInputs(), function (node) {
          if (predicate(node)) node.checked = true;
        });
        updateStatus(message);
      };

      var bindPreset = function (id, predicate, message) {
        document.getElementById(id).addEventListener("click", function () {
          addScopes(predicate, message);
        });
      };

      bindPreset("oauth-select-all-read", function (node) {
        return node.getAttribute("data-scope-class") === "read";
      }, "all readable scopes added");

      bindPreset("oauth-select-all-write", function (node) {
        return node.getAttribute("data-scope-class") === "write";
      }, "all write and effect scopes added");

      bindPreset("oauth-select-all", function () { return true; }, "all available scopes added");

      Array.prototype.forEach.call(scopeInputs, function (node) {
        node.addEventListener("change", function () { updateStatus("selection updated"); });
      });

      updateStatus("selection");
    })();
    </script>
    """
  end

  defp selected_scope_html(scope) do
    case split_scopes(scope) do
      [] -> "<span>no scopes selected</span>"
      scopes -> Enum.map_join(scopes, " ", &~s(<code>#{esc(&1)}</code>))
    end
  end

  defp split_scopes(nil), do: []
  defp split_scopes(scope) when is_binary(scope), do: String.split(scope, " ", trim: true)

  defp error_html(nil), do: ""
  defp error_html(message), do: ~s(<p class="error" role="alert">#{esc(message)}</p>)

  defp failure_message,
    do: "Passkey verification failed or expired. Review the exact grant and try again."

  defp render_unavailable(conn) do
    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · authorization unavailable</title>
      #{base_style()}
    </head>
    <body>
      <main class="card" aria-labelledby="oauth-title">
        <p class="prompt">owner@mcp-console:~/authorize $ unavailable</p>
        <h1 id="oauth-title">Authorization unavailable</h1>
        <p>This request is invalid, expired, denied, or already used. Start a new connection from the OAuth client.</p>
      </main>
    </body>
    </html>
    """

    send_html(conn, 410, body)
  end

  # The approval forms deliberately remain same-origin under `form-action 'self'`.
  # A direct external 302 from their POST is still a form-submission redirect, so
  # WebKit applies the source document's form-action policy to the callback and
  # blocks native-app loopback URIs. Complete the POST on the Console origin,
  # then perform an ordinary top-level navigation from a nonce-authorized page.
  # The fallback link keeps the one-time code deliverable if automatic navigation
  # is unavailable; the target is derived only from the staged, validated row.
  defp browser_handoff(conn, target, title, message) do
    nonce = conn.assigns[:csp_nonce]
    target_json = Jason.encode!(target, escape: :html_safe)

    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <meta name="referrer" content="no-referrer">
      <title>mcp-console · oauth handoff</title>
      #{base_style()}
    </head>
    <body>
      <main class="card" aria-labelledby="oauth-title">
        <p class="prompt">owner@mcp-console:~/authorize $ return</p>
        <h1 id="oauth-title">#{esc(title)}</h1>
        <p class="sub">#{esc(message)}</p>
        <p class="notice">If the OAuth client does not open automatically, continue there manually.</p>
        <div class="actions">
          <a id="oauth-client-continue" class="primary full handoff" href="#{esc(target)}" rel="noreferrer">Continue to OAuth client</a>
        </div>
      </main>
      <script nonce="#{nonce}">
      (function () {
        var target = #{target_json};
        window.location.replace(target);
      })();
      </script>
    </body>
    </html>
    """

    send_html(conn, 200, body)
  end

  # Every request/client/error/scope value entering `body` is escaped by esc/1;
  # script data uses Jason's `:html_safe` encoding and comes only from
  # server-generated WebAuthn options or the staged, validated callback URL. The
  # scope-preset script contains no request data and only checks enabled visible
  # controls. The CSP nonce is random base64url from McpWeb.Plugs.Csp.
  # sobelow_skip ["XSS.SendResp"]
  defp send_html(conn, status, body) do
    conn
    |> no_store()
    |> put_resp_content_type("text/html")
    |> send_resp(status, body)
  end

  defp no_store(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
  end

  defp base_style do
    """
    <style>
      *{box-sizing:border-box}html,body{margin:0;padding:0}
      body{min-height:100vh;background:#eceae1;color:#23261f;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;display:flex;justify-content:center;padding:7vh 1rem 3rem;background-image:linear-gradient(#0000000a 1px,transparent 1px),linear-gradient(90deg,#0000000a 1px,transparent 1px);background-size:22px 22px}
      .card{width:680px;max-width:96vw;background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:7px 7px 0 #d4cfc1;padding:26px}
      .prompt{color:#1f7a3d;font-size:12px;margin:0 0 6px}h1{font-size:21px;margin:0 0 4px}h2{font-size:13px;margin:20px 0 6px}.sub,.hint{color:#65685d;font-size:12px;line-height:1.5}
      dl{font-size:12px;display:grid;grid-template-columns:auto 1fr;gap:5px 12px;margin:18px 0}dt{color:#65685d}dd{margin:0;word-break:break-all}code{background:#e9e5da;padding:2px 5px;border-radius:4px}
      .scope-presets{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin:0 0 10px}.scope-presets-label,.scope-selection-status{color:#65685d;font-size:11px}.scope-presets .ghost{flex:0 1 auto;padding:8px 10px;font-size:12px}.scope-selection-status{margin-left:auto}.scope-group{display:flex;flex-wrap:wrap;gap:7px 11px;padding:8px 0;border-top:1px solid #e2ddcf}.context{color:#65685d;font-size:11px;min-width:92px}.scope{font-size:12px}.locked{opacity:.7}.tag{font-size:9px;border:1px solid;border-radius:3px;padding:1px 4px}.requested{color:#1f7a3d}.sensitive{color:#8a5a12}
      .notice{font-size:11px;line-height:1.5;background:#f3efe4;border:1px solid #e2ddcf;border-radius:6px;padding:10px;margin:15px 0}.danger,.error{color:#a8392b;background:#f1d6d0;border:1px solid #a8392b55;border-radius:6px;padding:9px 11px;font-size:12px;font-weight:700}
      .password-label{display:block;color:#65685d;font-size:12px;margin-top:18px}.field{display:flex;gap:8px;align-items:center;border:1.5px solid #23261f;border-radius:6px;background:#fff;padding:0 12px;margin-top:7px}.field span{color:#1f7a3d}.field input{width:100%;border:0;outline:0;background:transparent;padding:12px 0;font:14px inherit}
      .actions{display:flex;gap:12px;margin-top:20px}button{flex:1;border:1.5px solid #23261f;border-radius:6px;padding:12px;font:700 13px inherit;cursor:pointer}.primary{background:#1f7a3d;color:#f4f2ea;box-shadow:3px 3px 0 #14512a}.handoff{display:block;border:1.5px solid #23261f;border-radius:6px;padding:12px;text-align:center;text-decoration:none;font:700 13px inherit}.ghost{background:transparent}.full{width:100%}.selected{display:flex;flex-wrap:wrap;gap:6px;font-size:12px}
      @media (max-width:520px){.scope-selection-status{width:100%;margin-left:0}}
      @media (prefers-reduced-motion:reduce){*{scroll-behavior:auto!important}}
    </style>
    """
  end

  defp esc(value), do: value |> to_string() |> Plug.HTML.html_escape()
end
