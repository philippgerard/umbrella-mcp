defmodule McpWeb.Console.SecurityLive do
  @moduledoc """
  Passkeys / Security (§13.2). Enroll WebAuthn authenticators (the owner should
  register TWO hardware keys — a platform key + a roaming key kept in a safe;
  recovery for the sensitive tier is WebAuthn-only). These passkeys gate Console
  step-up and authorize the §13.5 approval ceremony. The registration ceremony
  runs in a colocated JS hook wrapping navigator.credentials.create().
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Security",
       webauthn_challenge: nil,
       pending_label: nil,
       registration_mode: nil,
       # Step-up (a fresh assertion from an EXISTING passkey) required before
       # enrolling/removing once any key is enrolled — a Console session alone is
       # not authority to change the passkey set (§13.2).
       stepup_challenge_bytes: nil,
       stepup_pending: nil
     )
     |> load_creds()}
  end

  defp load_creds(socket) do
    assign(socket,
      credentials: Mcp.Webauthn.list(),
      owner: Mcp.Auth.Config.owner_username(),
      rp_id: Mcp.Webauthn.rp_id()
    )
  end

  @impl true
  def handle_event("register_begin", params, socket) do
    intent = {:enroll, params["label"], params["attachment"]}

    if Mcp.Webauthn.enrolled?() do
      # A passkey already exists: enrolling another must be authorized by an
      # existing passkey (step-up), so a stolen Console session alone can't add an
      # attacker-controlled authenticator and then satisfy the §13.5 gate.
      {:noreply, begin_stepup(socket, intent)}
    else
      # Bootstrap: with zero passkeys the approval ceremony can't run at all, so
      # the session (owner password) is the only possible factor for the first key.
      {:noreply, start_registration(socket, params["label"], params["attachment"], :bootstrap)}
    end
  end

  def handle_event("stepup_verify", params, socket) do
    with bytes when is_binary(bytes) <- socket.assigns.stepup_challenge_bytes,
         pending when not is_nil(pending) <- socket.assigns.stepup_pending,
         challenge = Mcp.Webauthn.authentication_challenge(bytes),
         {:ok, _} <- Mcp.Webauthn.verify_assertion(assertion_from(params), challenge) do
      {:noreply, socket |> clear_stepup() |> resume_pending(pending)}
    else
      _ ->
        {:noreply,
         socket
         |> clear_stepup()
         |> put_flash(:error, "Passkey step-up failed — the action was not applied.")}
    end
  end

  def handle_event("register_complete", params, socket) do
    %{"attestationObject" => att, "clientDataJSON" => cdj} = params
    challenge = socket.assigns.webauthn_challenge
    mode = socket.assigns.registration_mode

    cond do
      is_nil(challenge) or mode not in [:bootstrap, :step_up] ->
        {:noreply, put_flash(socket, :error, "No registration in progress — try again.")}

      true ->
        case Mcp.Webauthn.verify_and_store_registration(
               att,
               cdj,
               challenge,
               socket.assigns.pending_label,
               mode
             ) do
          {:ok, cred} ->
            Mcp.Approvals.console_audit(
              socket.assigns.owner,
              "passkey_enroll",
              cred.credential_id
            )

            {:noreply,
             socket
             |> clear_registration()
             |> put_flash(:info, "Passkey enrolled.")
             |> load_creds()}

          {:error, reason} ->
            {:noreply,
             socket
             |> clear_registration()
             |> put_flash(:error, "Enrollment failed: #{inspect(reason)}")}
        end
    end
  end

  def handle_event("register_error", %{"message" => msg}, socket) do
    {:noreply,
     socket
     |> clear_registration()
     |> put_flash(:error, "Browser could not create a passkey: #{msg}")}
  end

  def handle_event("remove", %{"id" => id}, socket) do
    # Removing a passkey is a passkey-set change: require a step-up from an
    # existing key (removing your only key is authorized by that same key —
    # recovery from a total loss is the host-side break-glass, `Mcp.Recovery`).
    if Mcp.Webauthn.enrolled?() do
      {:noreply, begin_stepup(socket, {:remove, id})}
    else
      {:noreply, socket}
    end
  end

  # ── step-up ceremony (prove possession of an existing passkey) ────────────────

  defp begin_stepup(socket, pending) do
    bytes = :crypto.strong_rand_bytes(32)
    opts = Mcp.Webauthn.assertion_options(Mcp.Webauthn.authentication_challenge(bytes))

    socket
    |> assign(stepup_challenge_bytes: bytes, stepup_pending: pending)
    |> push_event("webauthn-stepup", opts)
  end

  defp clear_stepup(socket),
    do: assign(socket, stepup_challenge_bytes: nil, stepup_pending: nil)

  defp resume_pending(socket, {:enroll, label, attachment}),
    do: start_registration(socket, label, attachment, :step_up)

  defp resume_pending(socket, {:remove, id}), do: do_remove(socket, id)

  defp do_remove(socket, id) do
    case Mcp.Webauthn.delete(to_int(id)) do
      {:ok, cred} ->
        Mcp.Approvals.console_audit(socket.assigns.owner, "passkey_remove", cred.credential_id)
        socket |> put_flash(:info, "Passkey removed.") |> load_creds()

      _ ->
        put_flash(socket, :error, "Could not remove that passkey.")
    end
  end

  defp start_registration(socket, label, attachment, mode)
       when mode in [:bootstrap, :step_up] do
    challenge = Mcp.Webauthn.registration_challenge()
    opts = Mcp.Webauthn.creation_options(challenge, socket.assigns.owner, attachment: attachment)

    socket
    |> assign(webauthn_challenge: challenge, pending_label: label, registration_mode: mode)
    |> push_event("webauthn-create", opts)
  end

  defp clear_registration(socket),
    do: assign(socket, webauthn_challenge: nil, pending_label: nil, registration_mode: nil)

  defp assertion_from(params) do
    %{
      credential_id: params["credential_id"],
      authenticator_data: params["authenticator_data"],
      signature: params["signature"],
      client_data_json: params["client_data_json"]
    }
  end

  defp to_int(id) when is_integer(id), do: id
  defp to_int(id) when is_binary(id), do: String.to_integer(id)

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:security} path="~/security" flash={@flash}>
      <div id="passkey-enroll" phx-hook=".PasskeyEnroll">
        <.prompt path="~/security" cmd="passkey ls" />

        <div class="tc-card tc-card-pad mb-6 text-sm">
          <p class="text-[12.5px] leading-[1.65]" style="color:var(--ink-2)">
            # enroll <strong>two</strong> hardware passkeys — a platform key (this device's Touch ID /
            Windows Hello) and a roaming security key kept in a safe · recovery for sensitive actions is
            webauthn-only, so the second key is your backup against lockout
          </p>
          <div class="text-[11.5px] faint mt-3 mb-[18px]">
            rp_id: <span class="muted break-words">{@rp_id}</span> · {length(@credentials)} enrolled
          </div>
          <form id="passkey-enroll-form" phx-submit="register_begin">
            <label class="tc-label-strong" for="passkey-label">label (optional):</label>
            <div class="flex gap-[10px] flex-wrap items-center">
              <input
                id="passkey-label"
                type="text"
                name="label"
                placeholder="e.g. YubiKey 5C"
                class="tc-input strong"
                style="width:280px;max-width:100%"
              />
              <button type="submit" name="attachment" value="" class="tc-btn tc-btn-primary">
                + add passkey
              </button>
              <button
                type="submit"
                name="attachment"
                value="cross-platform"
                class="tc-btn tc-btn-ghost"
                style="border-color:var(--ink);color:var(--ink)"
              >
                + roaming key
              </button>
            </div>
          </form>
        </div>

        <.section_title>enrolled_passkeys</.section_title>
        <p :if={@credentials == []} class="tc-empty">
          ∅ none yet — add at least two before enabling the sensitive tier
        </p>

        <div :if={@credentials != []} class="tc-card">
          <table class="tc-table tc-reflow">
            <thead>
              <tr>
                <th>LABEL</th><th>AAGUID</th><th>SIGN</th><th>ENROLLED</th><th>LAST USED</th><th></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={c <- @credentials}>
                <td class="text-[13px] font-bold" data-label="label">⚿ {c.label || "(unlabeled)"}</td>
                <td class="mono text-[12px] faint" data-label="aaguid">
                  {String.slice(c.aaguid || "", 0, 8)}
                </td>
                <td class="muted" data-label="sign">{c.sign_count}</td>
                <td class="muted text-[11.5px]" data-label="enrolled">{abs_time(c.created_at)}</td>
                <td class="muted text-[12px]" data-label="last used">{rel_time(c.last_used_at)}</td>
                <td style="text-align:right" data-label="">
                  <button
                    class="tc-btn-link tc-btn-link-danger"
                    phx-click="remove"
                    phx-value-id={c.id}
                    data-confirm="Remove this passkey?"
                  >
                    rm
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".PasskeyEnroll">
        export default {
          mounted() {
            const toBuf = (s) => {
              s = s.replace(/-/g, "+").replace(/_/g, "/");
              const pad = s.length % 4; if (pad) s += "=".repeat(4 - pad);
              const bin = atob(s); const arr = new Uint8Array(bin.length);
              for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i);
              return arr.buffer;
            };
            const toB64 = (buf) => {
              const bytes = new Uint8Array(buf); let bin = "";
              for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
              return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
            };
            // Step-up: prove possession of an EXISTING passkey (a get() ceremony)
            // before the server will enroll or remove one. On success the server
            // resumes the pending action (the create() ceremony, or the delete).
            this.handleEvent("webauthn-stepup", async (opts) => {
              try {
                if (!window.PublicKeyCredential) {
                  this.pushEvent("register_error", {message: "This browser has no WebAuthn support."});
                  return;
                }
                const pk = {
                  challenge: toBuf(opts.challenge),
                  rpId: opts.rpId,
                  userVerification: opts.userVerification,
                  timeout: opts.timeout,
                  allowCredentials: (opts.allowCredentials || []).map((c) => ({type: "public-key", id: toBuf(c.id)})),
                };
                const cred = await navigator.credentials.get({publicKey: pk});
                this.pushEvent("stepup_verify", {
                  credential_id: toB64(cred.rawId),
                  authenticator_data: toB64(cred.response.authenticatorData),
                  signature: toB64(cred.response.signature),
                  client_data_json: toB64(cred.response.clientDataJSON),
                });
              } catch (e) {
                this.pushEvent("register_error", {message: (e && e.message) || String(e)});
              }
            });
            this.handleEvent("webauthn-create", async (opts) => {
              try {
                if (!window.PublicKeyCredential) {
                  this.pushEvent("register_error", {message: "This browser has no WebAuthn support."});
                  return;
                }
                const pk = {
                  challenge: toBuf(opts.challenge),
                  rp: opts.rp,
                  user: {id: toBuf(opts.user.id), name: opts.user.name, displayName: opts.user.displayName},
                  pubKeyCredParams: opts.pubKeyCredParams,
                  timeout: opts.timeout,
                  attestation: opts.attestation,
                  authenticatorSelection: opts.authenticatorSelection,
                  excludeCredentials: (opts.excludeCredentials || []).map((id) => ({type: "public-key", id: toBuf(id)})),
                };
                const cred = await navigator.credentials.create({publicKey: pk});
                this.pushEvent("register_complete", {
                  rawId: toB64(cred.rawId),
                  attestationObject: toB64(cred.response.attestationObject),
                  clientDataJSON: toB64(cred.response.clientDataJSON),
                });
              } catch (e) {
                this.pushEvent("register_error", {message: (e && e.message) || String(e)});
              }
            });
          }
        }
      </script>
    </.console_layout>
    """
  end
end
