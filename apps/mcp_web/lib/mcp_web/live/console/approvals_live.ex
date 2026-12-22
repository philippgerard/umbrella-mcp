defmodule McpWeb.Console.ApprovalsLive do
  @moduledoc """
  Approval Inbox (§13.5.3) — the human out-of-band confirmer. Subscribes to the
  PRIVATE `approvals:inbox` topic; lists staged sensitive actions with their
  resolved review, and approves via a fresh WebAuthn assertion (the challenge
  is the row-derived bytes) or rejects (no passkey). Approve runs verify → confirm
  → execute in one step; drift hard-fails. Tailnet + session gated like the rest.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components

  import McpWeb.Console.ApprovalComponents,
    only: [approval_review: 1]

  alias McpWeb.Console.ApprovalComponents

  @approval_ceremony_timeout_grace_ms 2_000
  @diagnostics_scope "diagnostics:read"
  @scope_approval_tools ~w(console.set_connection_scopes console.set_service_token_scopes)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())

    {:ok,
     socket
     |> assign(
       page_title: "Approvals",
       detail_id: nil,
       approval: nil,
       approval_render_revision: 0,
       approval_busy?: false,
       approval_ceremony: nil,
       pending: [],
       recent: [],
       origin_names: %{},
       diagnostic_clients: []
     )}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    {:noreply,
     socket
     |> clear_approval_ceremony()
     |> assign(page_title: "Approval", detail_id: id)
     |> load()}
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     socket
     |> clear_approval_ceremony()
     |> assign(page_title: "Approvals", detail_id: nil)
     |> load()}
  end

  defp load(%{assigns: %{detail_id: nil}} = socket) do
    socket
    |> update(:approval_render_revision, &(&1 + 1))
    |> assign(
      approval: nil,
      pending: Mcp.Approvals.list_pending_with_payload(),
      recent: Mcp.Approvals.recent(20),
      origin_names: conn_names(),
      diagnostic_clients: diagnostic_clients()
    )
  end

  defp load(%{assigns: %{detail_id: id}} = socket) do
    socket
    |> update(:approval_render_revision, &(&1 + 1))
    |> assign(
      approval: load_approval_detail(id),
      pending: [],
      recent: [],
      origin_names: conn_names(),
      diagnostic_clients: []
    )
  end

  defp load_approval_detail(id) do
    case Mcp.Approvals.get(id) do
      nil ->
        nil

      %{status: "pending"} = row ->
        row
        |> Mcp.Approvals.summary()
        |> Map.put(:payload, Mcp.Approvals.resolved_payload(row))

      row ->
        Mcp.Approvals.summary(row)
    end
  end

  # Map a staging connection id to its human name — the owner should see who
  # asked before approving. Service tokens read as their bare name.
  defp conn_names do
    Mcp.Console.connections() |> Map.new(&{&1.client_id, &1.client_name})
  rescue
    _ -> %{}
  end

  defp conn_label(_names, nil), do: "—"

  defp conn_label(names, cid) do
    case Map.get(names, cid) do
      nil -> cid |> String.replace_prefix("service:", "") |> String.slice(0, 24)
      name -> name
    end
  end

  @impl true
  def handle_info({:approval_ceremony_timeout, id, nonce}, socket) do
    if current_approval_ceremony?(socket, id, nonce) do
      {:noreply,
       socket
       |> clear_approval_ceremony()
       |> put_flash(:error, "Passkey timed out. Nothing changed; you can try again.")}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, load(socket)}

  def handle_info({:resolved, summary}, socket) do
    {:noreply, socket |> clear_approval_ceremony(summary[:id]) |> load()}
  end

  def handle_event("grant_diagnostics", %{"target" => target}, socket) do
    case current_diagnostic_client(target) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, "That connection is no longer available.")
         |> load()}

      %{active: false} ->
        {:noreply, put_flash(socket, :error, "That connection is inactive.")}

      %{pending: %{id: id}} ->
        {:noreply,
         put_flash(
           socket,
           :info,
           "This connection already has a scope change awaiting approval: #{id}."
         )}

      %{diagnostics_allowed?: true} ->
        {:noreply, put_flash(socket, :info, "Diagnostic access is already allowed.")}

      client ->
        requested = Enum.sort([@diagnostics_scope | client.scopes])

        effect = %{
          client.id_field => client.id,
          "scopes" => requested,
          "added" => [@diagnostics_scope],
          "removed" => [],
          "previous_scopes" => client.scopes,
          "created_by" => "console:#{owner()}"
        }

        {:ok, row, _disposition} =
          Mcp.Approvals.stage_once(client.tool, effect,
            connection_id: "console",
            principal: "console:#{owner()}",
            dedupe_fields: [client.id_field]
          )

        reviewed = Mcp.Approvals.resolved_payload(row)

        message =
          if @diagnostics_scope in List.wrap(reviewed["added"]) do
            "Diagnostic access staged for one passkey approval. Nothing has changed yet."
          else
            "Another scope change for this connection is already awaiting approval. Resolve it first."
          end

        {:noreply, socket |> put_flash(:info, message) |> load()}
    end
  end

  def handle_event("revoke_diagnostics", %{"target" => target}, socket) do
    case current_diagnostic_client(target) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, "That connection is no longer available.")
         |> load()}

      %{pending: %{}} ->
        {:noreply,
         put_flash(socket, :error, "Resolve the pending scope change before removing access.")}

      %{diagnostics_allowed?: false} ->
        {:noreply, socket |> put_flash(:info, "Diagnostic access is already disabled.") |> load()}

      client ->
        remaining = List.delete(client.scopes, @diagnostics_scope)

        case remove_diagnostics_scope(client, remaining) do
          {:ok, :token_revoked} ->
            Mcp.Approvals.console_audit(owner(), "service_token_revoke", client.id)

            {:noreply,
             socket
             |> put_flash(
               :info,
               "Diagnostic access was the token's only scope, so the service token was revoked. No passkey was required."
             )
             |> load()}

          {:ok, _result} ->
            Mcp.Approvals.console_audit(owner(), "diagnostics_scope_removed", client.target)

            {:noreply,
             socket
             |> put_flash(:info, "Diagnostic access removed. No passkey was required.")
             |> load()}

          {:error, :drift} ->
            {:noreply,
             socket
             |> put_flash(:error, "The connection changed. Refresh and try again.")
             |> load()}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, diagnostic_access_error(reason))}
        end
    end
  end

  @impl true
  def handle_event("approve_begin", _params, %{assigns: %{approval_busy?: true}} = socket),
    do: {:noreply, socket}

  def handle_event("approve_begin", %{"id" => id}, socket) do
    now = Mcp.Approvals.now()

    case approval_row_for_current_page(socket, id) do
      nil ->
        {:noreply, put_flash(socket, :error, unavailable_approval_message(id))}

      %{status: "pending", expires_at: expires_at} = row
      when expires_at > now ->
        challenge = Mcp.Webauthn.authentication_challenge(Mcp.Approvals.challenge(row))
        ceremony = new_approval_ceremony(id)

        opts =
          challenge
          |> Mcp.Webauthn.assertion_options()
          |> Map.put(:request_id, id)
          |> Map.put(:ceremony_nonce, ceremony.nonce)

        timer_ref =
          Process.send_after(
            self(),
            {:approval_ceremony_timeout, id, ceremony.nonce},
            opts.timeout + @approval_ceremony_timeout_grace_ms
          )

        {:noreply,
         socket
         |> assign(
           approval_busy?: true,
           approval_ceremony: Map.put(ceremony, :timer_ref, timer_ref)
         )
         |> push_event("webauthn-get", opts)}

      %{status: "pending"} ->
        Mcp.Approvals.sweep_expired()
        {:noreply, socket |> put_flash(:error, "That request expired.") |> load()}

      _resolved ->
        {:noreply, socket |> put_flash(:error, "That request is no longer pending.") |> load()}
    end
  end

  def handle_event("approve_complete", p, socket) do
    request_id = p["request_id"]
    ceremony_nonce = p["ceremony_nonce"]

    if current_approval_ceremony?(socket, request_id, ceremony_nonce) do
      approval = approval_snapshot(request_id)

      assertion = %{
        credential_id: p["credential_id"],
        authenticator_data: p["authenticator_data"],
        signature: p["signature"],
        client_data_json: p["client_data_json"]
      }

      socket =
        socket
        |> clear_approval_ceremony()
        |> complete_approval(request_id, assertion, approval)
        |> load()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "approve_error",
        %{"request_id" => id, "ceremony_nonce" => nonce, "message" => message},
        socket
      )
      when is_binary(message) do
    if current_approval_ceremony?(socket, id, nonce) do
      {:noreply,
       socket
       |> clear_approval_ceremony()
       |> put_flash(
         :error,
         "Passkey did not complete — #{bounded_browser_message(message)}. Nothing changed."
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("approve_error", _params, socket), do: {:noreply, socket}

  def handle_event("reject", %{"id" => id}, socket) do
    case Mcp.Approvals.deny(id) do
      {:ok, _row} ->
        {:noreply, socket |> put_flash(:info, "Request rejected.") |> load()}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "That request is no longer pending.")
         |> load()}
    end
  end

  @impl true
  def render(assigns) do
    console_path =
      if assigns.detail_id, do: "~/approvals/#{assigns.detail_id}", else: "~/approvals"

    assigns = assign(assigns, :console_path, console_path)

    ~H"""
    <.console_layout active={:approvals} path={@console_path} flash={@flash}>
      <div id="approvals">
        <.approval_detail
          :if={@detail_id}
          approval={@approval}
          request_id={@detail_id}
          origin_names={@origin_names}
          approval_busy?={@approval_busy?}
          approval_ceremony={@approval_ceremony}
        />
        <.approval_inbox
          :if={is_nil(@detail_id)}
          pending={@pending}
          recent={@recent}
          origin_names={@origin_names}
          approval_busy?={@approval_busy?}
          approval_ceremony={@approval_ceremony}
          diagnostic_clients={@diagnostic_clients}
        />
      </div>

      <div
        id="approval-assertion-hook"
        phx-hook=".ApprovalAssert"
        data-ceremony-request-id={@approval_ceremony && @approval_ceremony.request_id}
        data-ceremony-nonce={@approval_ceremony && @approval_ceremony.nonce}
        data-render-revision={@approval_render_revision}
        hidden
      >
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ApprovalAssert">
        export default {
          mounted() {
            this.abortController = null;
            this.ceremonyTimer = null;
            this.activeRequestId = null;
            this.activeCeremonyNonce = null;
            this.ceremonyPath = null;
            this.focusedRequestId = null;
            this.isDestroyed = false;
            this.onApprovalFocus = (event) => {
              const pendingCard = event.target?.closest?.(
                ".tc-card-pending[id^='approval-']"
              );

              if (pendingCard) {
                this.focusedRequestId = pendingCard.id.slice("approval-".length);
              } else if (
                event.target !== document.body &&
                event.target !== document.documentElement
              ) {
                this.focusedRequestId = null;
              }
            };
            document.addEventListener("focusin", this.onApprovalFocus);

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
            this.handleEvent("webauthn-get", async (opts) => {
              const request = {
                request_id: opts.request_id,
                ceremony_nonce: opts.ceremony_nonce,
              };

              this.abortController?.abort();
              if (this.ceremonyTimer) clearTimeout(this.ceremonyTimer);
              const controller = window.AbortController ? new AbortController() : null;
              this.abortController = controller;
              this.activeRequestId = opts.request_id;
              this.activeCeremonyNonce = opts.ceremony_nonce;
              this.ceremonyPath = window.location.pathname;
              this.ceremonyTimer = window.setTimeout(
                () => controller?.abort(),
                (opts.timeout || 120000) + 1000
              );

              try {
                if (!window.PublicKeyCredential) {
                  await this.pushEvent("approve_error", {
                    ...request,
                    message: "This browser has no WebAuthn support.",
                  });
                  return;
                }
                const pk = {
                  challenge: toBuf(opts.challenge),
                  rpId: opts.rpId,
                  userVerification: opts.userVerification,
                  timeout: opts.timeout,
                  allowCredentials: (opts.allowCredentials || []).map((c) => ({type: "public-key", id: toBuf(c.id)})),
                };
                const getOptions = {publicKey: pk};
                if (controller) getOptions.signal = controller.signal;
                const cred = await navigator.credentials.get(getOptions);
                await this.pushEvent("approve_complete", {
                  ...request,
                  credential_id: toB64(cred.rawId),
                  authenticator_data: toB64(cred.response.authenticatorData),
                  signature: toB64(cred.response.signature),
                  client_data_json: toB64(cred.response.clientDataJSON),
                });
              } catch (e) {
                const serverNonce = this.el.dataset.ceremonyNonce || null;
                if (
                  e?.name === "AbortError" &&
                  (this.isDestroyed || serverNonce !== opts.ceremony_nonce)
                ) return;
                await this.pushEvent("approve_error", {
                  ...request,
                  message: e?.name === "AbortError"
                    ? "the passkey request timed out or was cancelled"
                    : ((e && e.message) || String(e)),
                });
              } finally {
                if (this.ceremonyTimer) clearTimeout(this.ceremonyTimer);
                this.ceremonyTimer = null;
                if (this.abortController === controller) this.abortController = null;
              }
            });
          },

          updated() {
            const serverNonce = this.el.dataset.ceremonyNonce || null;
            let requestId = null;

            if (this.activeCeremonyNonce && serverNonce !== this.activeCeremonyNonce) {
              const ceremonyPath = this.ceremonyPath;
              if (ceremonyPath === window.location.pathname) requestId = this.activeRequestId;
              this.activeRequestId = null;
              this.activeCeremonyNonce = null;
              this.ceremonyPath = null;
              this.abortController?.abort();
            }

            const focusedRequestId = this.focusedRequestId;
            if (
              !requestId &&
              focusedRequestId &&
              !document.getElementById(`approval-${focusedRequestId}`)
            ) {
              requestId = focusedRequestId;
              this.focusedRequestId = null;
            }

            if (!requestId) return;
            requestAnimationFrame(() => {
              const resultTitle = document.getElementById(`approval-result-title-${requestId}`);
              const retryButton = document.getElementById(`approval-submit-${requestId}`);
              const auditRow = document.getElementById(`approval-audit-${requestId}`);
              ;(resultTitle || retryButton || auditRow)?.focus();
            });
          },

          destroyed() {
            this.isDestroyed = true;
            if (this.ceremonyTimer) clearTimeout(this.ceremonyTimer);
            this.abortController?.abort();
            document.removeEventListener("focusin", this.onApprovalFocus);
          }
        }
      </script>
    </.console_layout>
    """
  end

  defp approval_inbox(assigns) do
    ~H"""
    <.prompt path="~/approvals" cmd="approvals --inbox" />

    <.cmd_note>
      sensitive actions staged by an agent or Console page wait here · approving requires your
      passkey (signature bound to the exact staged effect) · rejecting needs no passkey
    </.cmd_note>

    <.diagnostic_access clients={@diagnostic_clients} />

    <p :if={@pending == []} class="tc-empty mb-7">
      ∅ no actions awaiting approval — <span class="green">queue clean</span>
    </p>

    <div class="flex flex-col gap-[11px] mb-7">
      <.approval_card
        :for={approval <- @pending}
        approval={approval}
        origin_names={@origin_names}
        detail_link?={true}
        busy?={@approval_busy?}
        active?={approval_ceremony_active?(@approval_ceremony, approval.id)}
      />
    </div>

    <div class="tc-prompt" style="margin-bottom:12px">
      <span class="green">$</span> tail audit.log <span class="faint">— signed trail</span>
    </div>
    <div class="tc-card">
      <table class="tc-table tc-reflow">
        <thead>
          <tr>
            <th>TOOL</th><th>STATUS</th><th>ORIGIN</th><th>SHA</th><th>REQUESTED</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={approval <- @recent} id={"approval-audit-#{approval.id}"} tabindex="-1">
            <td class="mono text-[12.5px]" style="color:var(--ink-2)" data-label="tool">
              {approval.tool}
            </td>
            <td data-label="status">
              <span class={["tc-pill", audit_pill(approval)]}>
                {audit_mark(approval)} {audit_label(approval)}
              </span>
            </td>
            <td class="text-[12px] muted" data-label="origin">
              <bdi dir="auto">{ApprovalComponents.safe_display_text(
                conn_label(@origin_names, approval.origin_connection_id)
              )}</bdi>
            </td>
            <td class="mono faint text-[12px]" data-label="sha">{approval.sha_short}</td>
            <td class="muted text-[12px]" data-label="requested">
              {rel_time(approval.requested_at)}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp diagnostic_access(assigns) do
    ~H"""
    <section id="diagnostic-access" class="mb-7" aria-labelledby="diagnostic-access-title">
      <div class="tc-prompt" style="margin-bottom:12px">
        <span class="green">$</span>
        <span id="diagnostic-access-title">diagnostics access</span>
        <span class="faint">— connection authority</span>
      </div>

      <p class="tc-note mb-3">
        A named OAuth connection or service token can receive
        <span class="mono">diagnostics:read</span> after one passkey approval. Its structured
        diagnostic reads then run inline and remain audited; they never create per-request
        approvals. Removing access is immediate; a service token with no other scope is
        revoked. Per-scope expiry is not available yet.
      </p>

      <p :if={@clients == []} class="tc-empty">
        ∅ no active or retained MCP connections
      </p>

      <div :if={@clients != []} class="tc-card">
        <table class="tc-table tc-reflow">
          <thead>
            <tr>
              <th>CONNECTION</th><th>KIND</th><th>DIAGNOSTICS</th><th>ACTION</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={client <- @clients}
              id={"diagnostic-access-#{diagnostic_dom_id(client.target)}"}
            >
              <td data-label="connection">
                <bdi dir="auto">{ApprovalComponents.safe_display_text(client.name)}</bdi>
                <div class="mono faint text-[11px]">{client.target}</div>
              </td>
              <td data-label="kind">
                <span class="tc-pill tc-pill-idle">{diagnostic_kind_label(client.kind)}</span>
              </td>
              <td data-label="diagnostics">
                <span class={[
                  "tc-pill",
                  diagnostic_access_pill(client)
                ]}>
                  {diagnostic_access_label(client)}
                </span>
              </td>
              <td data-label="action">
                <div class="flex flex-wrap items-center gap-2">
                  <.link
                    :if={client.pending}
                    id={"diagnostic-review-#{diagnostic_dom_id(client.target)}"}
                    navigate={"/approvals/#{client.pending.id}"}
                    class="tc-btn-link"
                  >
                    review pending scope change
                  </.link>
                  <button
                    :if={!client.pending and client.active and !client.diagnostics_allowed?}
                    id={"diagnostic-allow-#{diagnostic_dom_id(client.target)}"}
                    type="button"
                    class="tc-btn tc-btn-sm tc-btn-primary"
                    phx-click="grant_diagnostics"
                    phx-value-target={client.target}
                  >
                    always allow · passkey
                  </button>
                  <button
                    :if={!client.pending and client.active and client.diagnostics_allowed?}
                    id={"diagnostic-deny-#{diagnostic_dom_id(client.target)}"}
                    type="button"
                    class="tc-btn tc-btn-sm tc-btn-danger"
                    phx-click="revoke_diagnostics"
                    phx-value-target={client.target}
                    data-confirm={diagnostic_removal_confirmation(client)}
                  >
                    {diagnostic_removal_label(client)}
                  </button>
                  <span :if={!client.active and !client.pending} class="faint text-[11px]">
                    inactive credential
                  </span>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  defp approval_detail(assigns) do
    ~H"""
    <.prompt path={"~/approvals/#{@request_id}"} cmd="approvals --show" />

    <div id="approval-detail" class="mb-4 flex items-center justify-between flex-wrap gap-3">
      <.link navigate="/approvals" class="tc-btn-link">← all approvals</.link>
      <span class="mono text-[11px] faint" style="overflow-wrap:anywhere">
        request {@request_id}
      </span>
    </div>

    <%= cond do %>
      <% is_nil(@approval) -> %>
        <p id="approval-not-found" class="tc-empty">
          ∅ this approval request does not exist
        </p>
      <% detail_pending?(@approval) -> %>
        <.cmd_note>
          nothing has changed yet · review this exact staged effect before starting the fresh
          passkey ceremony · rejecting needs no passkey
        </.cmd_note>
        <.approval_card
          approval={@approval}
          origin_names={@origin_names}
          detail_link?={false}
          busy?={@approval_busy?}
          active?={approval_ceremony_active?(@approval_ceremony, @approval.id)}
        />
      <% true -> %>
        <.resolved_approval approval={@approval} origin_names={@origin_names} />
    <% end %>
    """
  end

  defp approval_card(assigns) do
    ~H"""
    <div id={"approval-#{@approval.id}"} class="tc-card-pending">
      <div class="flex items-center justify-between flex-wrap gap-3">
        <div>
          <div class="text-[14px] font-bold">⚠ {@approval.tool}</div>
          <div
            :if={!ApprovalComponents.reviewable_tool?(@approval.tool)}
            id={"approval-echo-#{@approval.id}"}
            class="text-[11.5px] muted mt-1"
            style="overflow-wrap:anywhere"
          >
            <bdi dir="auto">{ApprovalComponents.safe_display_text(echo(@approval.payload))}</bdi>
          </div>
          <.approval_review
            :if={ApprovalComponents.reviewable_tool?(@approval.tool)}
            request_id={@approval.id}
            tool={@approval.tool}
            payload={@approval.payload}
          />
          <div class="text-[11px] faint mt-1">
            via
            <bdi dir="auto">{ApprovalComponents.safe_display_text(
              conn_label(@origin_names, @approval.origin_connection_id)
            )}</bdi>
            · sha {@approval.sha_short} · expires {rel_time(@approval.expires_at)}
            <span :if={@detail_link?}>
              ·
              <.link
                id={"approval-open-#{@approval.id}"}
                navigate={"/approvals/#{@approval.id}"}
                class="tc-btn-link"
              >
                open request
              </.link>
            </span>
          </div>
        </div>
        <div class="flex gap-[9px]">
          <button
            type="button"
            class="tc-btn tc-btn-sm tc-btn-ghost"
            phx-click="reject"
            phx-value-id={@approval.id}
            data-confirm="Reject this action?"
            disabled={@busy?}
          >
            reject
          </button>
          <button
            type="button"
            id={"approval-submit-#{@approval.id}"}
            class="tc-btn tc-btn-sm tc-btn-primary"
            phx-click="approve_begin"
            phx-value-id={@approval.id}
            phx-disable-with="waiting for passkey…"
            disabled={@busy?}
          >
            <%= if @active? do %>
              waiting for passkey…
            <% else %>
              ⊕ approve · passkey
            <% end %>
          </button>
        </div>
      </div>
      <p
        :if={@active?}
        id={"approval-ceremony-status-#{@approval.id}"}
        class="tc-scope-review-status"
        role="status"
        aria-live="polite"
      >
        Passkey ceremony in progress. This exact request will update here after completion.
      </p>
    </div>
    """
  end

  defp resolved_approval(assigns) do
    approval = Map.put(assigns.approval, :status, detail_status(assigns.approval))

    assigns =
      assigns
      |> assign(:approval, approval)
      |> assign(:terminal, approval_terminal(approval))

    ~H"""
    <article
      id={"approval-resolved-#{@approval.id}"}
      class="tc-card tc-approval-terminal"
      data-status={@approval.status}
      data-outcome={@terminal.label}
      aria-labelledby={"approval-result-title-#{@approval.id}"}
      aria-describedby="approval-result-status"
    >
      <header class="tc-row-head tc-approval-terminal-head">
        <span>APPROVAL REQUEST</span>
        <span class={["tc-pill", @terminal.pill]}>
          {@terminal.mark} {@terminal.label}
        </span>
      </header>

      <div class="tc-card-pad tc-approval-terminal-body">
        <div>
          <p class="tc-approval-terminal-kicker">{@terminal.heading}</p>
          <h2
            id={"approval-result-title-#{@approval.id}"}
            class="tc-approval-terminal-title"
            tabindex="-1"
          >
            {@approval.tool}
          </h2>
          <p
            id="approval-result-status"
            class="tc-approval-terminal-status"
            role="status"
            aria-live="polite"
          >
            {@terminal.message}
          </p>
        </div>

        <dl class="tc-scope-review-grid tc-approval-terminal-meta">
          <dt class="tc-scope-review-label">origin</dt>
          <dd>
            <bdi dir="auto">{ApprovalComponents.safe_display_text(
              conn_label(@origin_names, @approval.origin_connection_id)
            )}</bdi>
          </dd>

          <dt class="tc-scope-review-label">requested</dt>
          <dd>{rel_time(@approval.requested_at)}</dd>

          <dt class="tc-scope-review-label">effect sha</dt>
          <dd class="mono"><bdi dir="ltr">{@approval.sha_short}</bdi></dd>

          <dt class="tc-scope-review-label">request id</dt>
          <dd class="mono"><bdi dir="ltr">{@approval.id}</bdi></dd>
        </dl>
      </div>
    </article>
    """
  end

  defp detail_pending?(%{status: "pending", expires_at: expires_at, payload: payload})
       when is_integer(expires_at) and is_map(payload),
       do: expires_at > Mcp.Approvals.now()

  defp detail_pending?(_approval), do: false

  defp detail_status(%{status: "pending", expires_at: expires_at})
       when is_integer(expires_at) do
    if expires_at <= Mcp.Approvals.now(), do: "expired", else: "pending"
  end

  defp detail_status(%{status: status}), do: status

  defp approval_terminal(%{status: "executed", execution_ok: true}) do
    %{
      heading: "REQUEST COMPLETE",
      label: "executed",
      mark: "✓",
      pill: "tc-pill-ok",
      message:
        "The approved effect executed successfully. This request is complete and cannot be approved again."
    }
  end

  defp approval_terminal(%{status: "executed", execution_ok: false}) do
    %{
      heading: "EXECUTION FAILED",
      label: "failed",
      mark: "✗",
      pill: "tc-pill-err",
      message:
        "The approval was accepted, but execution failed. This request was consumed; resolve the failure before staging a fresh request."
    }
  end

  defp approval_terminal(%{status: "executed"}) do
    %{
      heading: "OUTCOME PENDING",
      label: "finalizing",
      mark: "•",
      pill: "tc-pill-idle",
      message:
        "Execution was claimed, but no durable outcome is available yet. Check current state before retrying."
    }
  end

  defp approval_terminal(%{status: "approved"}) do
    %{
      heading: "APPROVAL ACCEPTED",
      label: "approved",
      mark: "✓",
      pill: "tc-pill-idle",
      message:
        "The approval was accepted, but execution has not reached a durable outcome. Check current state before retrying."
    }
  end

  defp approval_terminal(%{status: status}) when status in ["denied", "rejected"] do
    %{
      heading: "REQUEST CLOSED",
      label: "rejected",
      mark: "✗",
      pill: "tc-pill-off",
      message: "Rejected by the owner. No effect was executed; a fresh request is required."
    }
  end

  defp approval_terminal(%{status: "expired"}) do
    %{
      heading: "APPROVAL WINDOW CLOSED",
      label: "expired",
      mark: "⌛",
      pill: "tc-pill-off",
      message: "The approval window expired. No effect was executed; a fresh request is required."
    }
  end

  defp approval_terminal(%{status: status}) when status in ["failed", "error"] do
    %{
      heading: "REQUEST FAILED",
      label: "failed",
      mark: "✗",
      pill: "tc-pill-err",
      message:
        "This request ended without a successful effect. Review the failure before staging a fresh request."
    }
  end

  defp approval_terminal(%{status: status}) do
    %{
      heading: "REQUEST CLOSED",
      label: status,
      mark: "•",
      pill: "tc-pill-off",
      message: "This request is no longer awaiting approval and cannot be approved again."
    }
  end

  defp audit_pill(%{status: "executed", execution_ok: true}), do: "tc-pill-ok"

  defp audit_pill(%{status: "executed", execution_ok: false}), do: "tc-pill-off"

  defp audit_pill(%{status: status})
       when status in ["denied", "rejected", "expired", "failed"],
       do: "tc-pill-off"

  defp audit_pill(_), do: "tc-pill-idle"

  defp audit_mark(%{status: "executed", execution_ok: true}), do: "✓"
  defp audit_mark(%{status: "executed", execution_ok: false}), do: "✗"

  defp audit_mark(%{status: status})
       when status in ["denied", "rejected", "expired", "failed"],
       do: "✗"

  defp audit_mark(_), do: "•"

  defp audit_label(%{status: "executed", execution_ok: false}), do: "failed"
  defp audit_label(%{status: status}), do: status

  defp echo(nil), do: "(unavailable)"

  defp echo(payload) when is_map(payload) do
    payload
    |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
    |> Enum.map_join("  ·  ", fn {k, v} -> "#{k}: #{fmt(v)}" end)
  end

  defp echo(other), do: fmt(other)

  defp complete_approval(socket, request_id, assertion, approval) do
    execution_context = %{
      console_session_id: socket.assigns[:console_session_id],
      live_view_pid: self()
    }

    case Mcp.Approvals.confirm_with_assertion(request_id, assertion, execution_context) do
      {:ok, outcome} ->
        {level, message} = approval_success_notice(approval, outcome)
        put_flash(socket, level, message)

      {:error, :drift} ->
        put_flash(socket, :error, "The target changed since staging — re-stage the action.")

      {:error, {:not_pending, _status}} ->
        put_flash(socket, :error, "That request is no longer pending.")

      {:error, reason} ->
        put_flash(socket, :error, "Approval failed — #{reason_text(reason)}")
    end
  end

  defp approval_row_for_current_page(%{assigns: %{detail_id: detail_id}}, id)
       when is_binary(detail_id) and detail_id != id,
       do: nil

  defp approval_row_for_current_page(%{assigns: %{detail_id: nil, pending: pending}}, id) do
    if Enum.any?(pending, &(&1.id == id)), do: Mcp.Approvals.get(id)
  end

  defp approval_row_for_current_page(_socket, id), do: Mcp.Approvals.get(id)

  defp unavailable_approval_message(id) do
    case Mcp.Approvals.get(id) do
      nil -> "That request no longer exists."
      %{status: "pending"} -> "That request is not available for review on this page."
      _resolved -> "That request is no longer pending."
    end
  end

  defp new_approval_ceremony(request_id) do
    %{
      request_id: request_id,
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    }
  end

  defp current_approval_ceremony?(
         %{assigns: %{approval_busy?: true, approval_ceremony: ceremony}},
         request_id,
         nonce
       )
       when is_binary(request_id) and is_binary(nonce) do
    match?(%{request_id: ^request_id, nonce: ^nonce}, ceremony)
  end

  defp current_approval_ceremony?(_socket, _request_id, _nonce), do: false

  defp approval_ceremony_active?(%{request_id: request_id}, request_id), do: true
  defp approval_ceremony_active?(_ceremony, _request_id), do: false

  defp clear_approval_ceremony(socket, request_id) do
    case socket.assigns.approval_ceremony do
      %{request_id: ^request_id} -> clear_approval_ceremony(socket)
      _ceremony -> socket
    end
  end

  defp clear_approval_ceremony(socket) do
    case socket.assigns.approval_ceremony do
      %{timer_ref: timer_ref} -> Process.cancel_timer(timer_ref)
      _ceremony -> :ok
    end

    assign(socket, approval_busy?: false, approval_ceremony: nil)
  end

  defp bounded_browser_message(message) do
    message
    |> String.replace(~r/[\x00-\x1F\x7F]/u, " ")
    |> String.trim()
    |> String.slice(0, 160)
    |> case do
      "" -> "the browser cancelled the request"
      clean -> clean
    end
  end

  defp approval_snapshot(id) do
    case Mcp.Approvals.get(id) do
      %{status: "pending"} = row ->
        %{tool: row.tool, payload: Mcp.Approvals.resolved_payload(row)}

      _ ->
        nil
    end
  end

  defp approval_success_notice(%{tool: tool, payload: payload}, outcome),
    do: ApprovalComponents.success_notice(tool, payload, outcome)

  defp approval_success_notice(_approval, _outcome), do: {:info, "Approved and applied."}

  # Executor outcomes come back as {:error, reason} where reason is usually a
  # known atom; render those as plain words rather than an inspect/1 dump.
  defp reason_text(reason) when is_atom(reason),
    do: reason |> to_string() |> String.replace("_", " ")

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  # Effect values are scalars for most tools, but some carry lists (a bulk
  # removal's id/name lists — joined for readability) or nested maps (an
  # auto-policy grant's constraints) — interpolating those with #{} would
  # raise, so anything non-scalar falls back to inspect.
  defp fmt(v) when is_binary(v), do: v
  defp fmt(v) when is_number(v) or is_boolean(v) or is_atom(v), do: to_string(v)

  defp fmt(l) when is_list(l) do
    if Enum.all?(l, &(is_binary(&1) or is_number(&1))),
      do: Enum.join(l, ", "),
      else: inspect(l)
  end

  defp fmt(v), do: inspect(v)

  defp current_diagnostic_client(target) when is_binary(target) do
    diagnostic_clients() |> Enum.find(&(&1.target == target))
  end

  defp current_diagnostic_client(_target), do: nil

  defp diagnostic_clients do
    pending = pending_scope_changes()

    oauth =
      Enum.map(Mcp.Console.connections(), fn connection ->
        target = "oauth:" <> connection.client_id

        diagnostic_client(
          :oauth,
          target,
          connection.client_id,
          "connection_id",
          "console.set_connection_scopes",
          connection.client_name,
          connection.scopes,
          Enum.any?(connection.tokens, &(&1.access_active or &1.refresh_active)),
          pending[target]
        )
      end)

    service_tokens =
      Enum.map(Mcp.Auth.ServiceTokens.list(), fn token ->
        target = "token:#{token.id}"
        scopes = String.split(token.scope || "", " ", trim: true)
        active = !token.revoked and not diagnostic_token_expired?(token)

        diagnostic_client(
          :service_token,
          target,
          to_string(token.id),
          "token_id",
          "console.set_service_token_scopes",
          token.name,
          scopes,
          active,
          pending[target]
        )
      end)

    (oauth ++ service_tokens)
    |> Enum.sort_by(fn client -> {!client.active, String.downcase(client.name || "")} end)
  rescue
    _ -> []
  end

  defp diagnostic_client(kind, target, id, id_field, tool, name, scopes, active, pending) do
    scopes = scopes |> Enum.uniq() |> Enum.sort()

    %{
      kind: kind,
      target: target,
      id: id,
      id_field: id_field,
      tool: tool,
      name: name,
      scopes: scopes,
      active: active,
      diagnostics_allowed?: @diagnostics_scope in scopes,
      pending: pending
    }
  end

  defp pending_scope_changes do
    @scope_approval_tools
    |> Mcp.Approvals.list_pending_with_payload()
    |> Enum.reduce(%{}, fn approval, acc ->
      case diagnostic_target(approval.tool, approval.payload) do
        nil -> acc
        target -> Map.put_new(acc, target, approval)
      end
    end)
  end

  defp diagnostic_target("console.set_connection_scopes", %{"connection_id" => id}),
    do: "oauth:" <> to_string(id)

  defp diagnostic_target("console.set_service_token_scopes", %{"token_id" => id}),
    do: "token:" <> to_string(id)

  defp diagnostic_target(_tool, _payload), do: nil

  defp remove_diagnostics_scope(%{kind: :oauth} = client, remaining) do
    Mcp.Console.set_connection_scopes_if_current(client.id, client.scopes, remaining)
  end

  defp remove_diagnostics_scope(%{kind: :service_token} = client, []) do
    case Mcp.Auth.ServiceTokens.revoke_if_scopes_current(
           String.to_integer(client.id),
           client.scopes
         ) do
      {:ok, :revoked} -> {:ok, :token_revoked}
      other -> other
    end
  end

  defp remove_diagnostics_scope(%{kind: :service_token} = client, remaining) do
    Mcp.Auth.ServiceTokens.set_scopes_if_current(
      String.to_integer(client.id),
      client.scopes,
      remaining
    )
  end

  defp diagnostic_token_expired?(%{expires_at: nil}), do: false

  defp diagnostic_token_expired?(%{expires_at: expires_at}) when is_integer(expires_at),
    do: expires_at <= System.system_time(:second)

  defp diagnostic_token_expired?(_token), do: true

  defp diagnostic_access_label(%{pending: %{}}), do: "approval pending"
  defp diagnostic_access_label(%{active: false}), do: "inactive"
  defp diagnostic_access_label(%{diagnostics_allowed?: true}), do: "always allowed"
  defp diagnostic_access_label(_client), do: "not allowed"

  defp diagnostic_access_pill(%{pending: %{}}), do: "tc-pill-idle"
  defp diagnostic_access_pill(%{active: false}), do: "tc-pill-off"
  defp diagnostic_access_pill(%{diagnostics_allowed?: true}), do: "tc-pill-ok"
  defp diagnostic_access_pill(_client), do: "tc-pill-off"

  defp diagnostic_kind_label(:oauth), do: "oauth"
  defp diagnostic_kind_label(:service_token), do: "service token"

  defp diagnostic_dom_id(target), do: String.replace(target, ~r/[^a-zA-Z0-9_-]/, "-")

  defp diagnostic_removal_label(%{kind: :service_token, scopes: [@diagnostics_scope]}),
    do: "revoke token"

  defp diagnostic_removal_label(_client), do: "not allowed"

  defp diagnostic_removal_confirmation(%{
         kind: :service_token,
         scopes: [@diagnostics_scope],
         name: name
       }) do
    "Diagnostic access is #{name}'s only scope. Revoke the entire service token? This takes effect on the next request and needs no passkey."
  end

  defp diagnostic_removal_confirmation(%{name: name}) do
    "Remove diagnostic access from #{name}? This takes effect on the next request and needs no passkey."
  end

  defp diagnostic_access_error(reason) when is_binary(reason), do: reason

  defp diagnostic_access_error(reason) when is_atom(reason),
    do: reason |> to_string() |> String.replace("_", " ")

  defp diagnostic_access_error(_reason), do: "Could not remove diagnostic access."

  defp owner, do: Mcp.Auth.Config.owner_username()
end
