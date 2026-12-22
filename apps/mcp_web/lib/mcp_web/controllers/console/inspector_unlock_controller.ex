defmodule McpWeb.Console.InspectorUnlockController do
  @moduledoc """
  Fresh-passkey ceremony for the read-only Inspector.

  Challenge bytes live only in `Mcp.Security.StepUpChallenges` and are consumed
  before WebAuthn verification. A successful assertion renews the cookie and
  opens one absolute 15-minute window; a failed attempt mints a different
  challenge for an explicit retry.
  """
  use McpWeb, :controller

  alias Mcp.Security.StepUpChallenges
  alias Mcp.Webauthn
  alias McpWeb.Console.InspectorAccess

  @purpose :inspector

  def new(conn, params) do
    return_to = StepUpChallenges.sanitize_return_to(params["return_to"])
    conn = InspectorAccess.no_store(conn)

    if InspectorAccess.valid?(get_session(conn)) do
      redirect(conn, to: return_to)
    else
      conn
      |> InspectorAccess.revoke_console_session()
      |> render_unlock(return_to, nil, 200)
    end
  end

  def create(conn, params) do
    conn = InspectorAccess.no_store(conn)

    case consume_challenge(conn) do
      {:ok, issued} -> verify_and_grant(conn, params, issued)
      {:error, _reason} -> render_unlock(conn, "/inspector", failure_message(), 401)
    end
  end

  defp verify_and_grant(conn, params, issued) do
    challenge = Webauthn.authentication_challenge(issued.challenge)

    with true <- Webauthn.enrolled?(),
         {:ok, assertion} <- assertion_from(params),
         {:ok, verified} <- Webauthn.verify_assertion(assertion, challenge),
         %{id: credential_row_id} <- Webauthn.get_by_credential_id(verified.credential_id) do
      # Build both halves of the authority before auditing. If the audit append
      # fails, this renewed conn is never returned to the browser and its orphaned
      # server grant expires on its own.
      conn =
        InspectorAccess.grant(
          conn,
          verified.credential_id,
          credential_row_id
        )

      # The access window is authority, so append its audit row before returning
      # the renewed cookie to the browser. Row clicks and asset reads do not
      # create audit noise.
      Mcp.Approvals.console_audit(
        Mcp.Auth.Config.owner_username(),
        "inspector_unlock",
        nil
      )

      conn
      |> redirect(to: issued.return_to)
    else
      _ -> render_unlock(conn, issued.return_to, failure_message(), 401)
    end
  end

  defp render_unlock(conn, return_to, error, status) do
    {conn, session_id} = InspectorAccess.ensure_console_session_id(conn)
    return_to = StepUpChallenges.sanitize_return_to(return_to)

    if Webauthn.enrolled?() do
      {:ok, issued} = StepUpChallenges.issue(session_id, @purpose, return_to)
      challenge = Webauthn.authentication_challenge(issued.challenge)
      options = Webauthn.assertion_options(challenge)
      options_json = Jason.encode!(options, escape: :html_safe)

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(status, page(options_json, error, conn.assigns[:csp_nonce]))
    else
      StepUpChallenges.invalidate(session_id, @purpose)

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(403, unavailable_page(conn.assigns[:csp_nonce]))
    end
  end

  defp consume_challenge(conn) do
    case get_session(conn, :console_session_id) do
      session_id when is_binary(session_id) -> StepUpChallenges.consume(session_id, @purpose)
      _ -> {:error, :not_found}
    end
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

  defp failure_message,
    do: "Passkey verification failed or expired. No Inspector access was granted."

  defp page(options_json, error, nonce) do
    error_html =
      if error do
        ~s(<p id="inspector-unlock-error" class="error" role="alert">#{Plug.HTML.html_escape(error)}</p>)
      else
        ""
      end

    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · inspector unlock</title>
      #{base_style()}
    </head>
    <body>
      <main class="card" aria-labelledby="inspector-unlock-title">
        <p class="prompt">owner@mcp-console:~/inspector $ step-up</p>
        <h1 id="inspector-unlock-title">Unlock Inspector</h1>
        <p>Use an enrolled passkey to open a non-renewing 15-minute read window.</p>
        #{error_html}
        <button id="inspector-passkey-button" type="button">Verify passkey</button>
        <p id="inspector-passkey-browser-error" class="error" role="alert" hidden></p>
        <form id="inspector-passkey-form" method="post" action="/inspector/unlock" hidden>
          <input type="hidden" name="_csrf_token" value="#{Plug.HTML.html_escape(Plug.CSRFProtection.get_csrf_token())}">
          <input type="hidden" name="credential_id" id="inspector-pk-credential">
          <input type="hidden" name="authenticator_data" id="inspector-pk-authenticator">
          <input type="hidden" name="signature" id="inspector-pk-signature">
          <input type="hidden" name="client_data_json" id="inspector-pk-client-data">
        </form>
        <p class="foot"><a href="/">Cancel</a> · Access does not slide on activity.</p>
      </main>
      <script nonce="#{nonce}">
      (function () {
        var opts = #{options_json};
        var button = document.getElementById("inspector-passkey-button");
        var browserError = document.getElementById("inspector-passkey-browser-error");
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
        button.addEventListener("click", async function () {
          browserError.hidden = true;
          if (!window.PublicKeyCredential) {
            browserError.textContent = "This browser does not support WebAuthn.";
            browserError.hidden = false;
            return;
          }
          try {
            var publicKey = {
              challenge: toBuffer(opts.challenge),
              rpId: opts.rpId,
              userVerification: "required",
              timeout: opts.timeout,
              allowCredentials: (opts.allowCredentials || []).map(function (credential) {
                return {type: "public-key", id: toBuffer(credential.id)};
              })
            };
            var credential = await navigator.credentials.get({publicKey: publicKey});
            document.getElementById("inspector-pk-credential").value = toBase64(credential.rawId);
            document.getElementById("inspector-pk-authenticator").value = toBase64(credential.response.authenticatorData);
            document.getElementById("inspector-pk-signature").value = toBase64(credential.response.signature);
            document.getElementById("inspector-pk-client-data").value = toBase64(credential.response.clientDataJSON);
            document.getElementById("inspector-passkey-form").submit();
          } catch (error) {
            browserError.textContent = (error && error.message) || String(error);
            browserError.hidden = false;
          }
        });
      })();
      </script>
    </body>
    </html>
    """
  end

  defp unavailable_page(_nonce) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · inspector unavailable</title>
      #{base_style()}
    </head>
    <body>
      <main class="card" aria-labelledby="inspector-unavailable-title">
        <p class="prompt">owner@mcp-console:~/inspector $ step-up</p>
        <h1 id="inspector-unavailable-title">Inspector unavailable</h1>
        <p>An enrolled passkey is required. Password authentication cannot open the Inspector.</p>
        <p class="foot"><a id="inspector-security-link" href="/security">Open Security</a> to enroll a passkey.</p>
      </main>
    </body>
    </html>
    """
  end

  defp base_style do
    """
    <style>
      *{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:start center;padding:14vh 1rem 2rem;background:#eceae1;color:#23261f;font:14px ui-monospace,SFMono-Regular,Menlo,monospace}.card{width:520px;max-width:94vw;padding:28px;background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:7px 7px 0 #d4cfc1}h1{font-size:21px;margin:6px 0 12px}.prompt{color:#1f7a3d;font-size:12px}.foot{margin-top:18px;font-size:12px;color:#5f6359}button{width:100%;margin-top:12px;padding:12px;border:1.5px solid #23261f;border-radius:6px;background:#1f7a3d;color:#fff;font:700 13px ui-monospace,SFMono-Regular,Menlo,monospace;cursor:pointer}.error{padding:9px 11px;border:1px solid #a8392b;background:#f1d6d0;color:#8a2d22;font-size:12px}a{color:#14512a}
    </style>
    """
  end
end
