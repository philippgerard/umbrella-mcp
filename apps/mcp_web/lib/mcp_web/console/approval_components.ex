defmodule McpWeb.Console.ApprovalComponents do
  @moduledoc """
  Concise, reusable approval presentation for Console-originated sensitive
  changes, including Tasks, Triggers, delegated Automation policies, and
  security-sensitive Settings and uncertain email-delivery classifications.

  The default view names the authority being granted without dumping nested
  payload maps. Exact persisted bytes remain available behind progressive
  disclosure for owners who need to inspect the full binding.
  """

  use Phoenix.Component
  import McpWeb.Console.Components, only: [pluralize: 2]

  @automation_tools ~w(
    cron.schedule_create
    cron.schedule_update
    cron.schedule_delete
    cron.schedule_run_now
    trigger.create
    trigger.update
    trigger.delete
    trigger.fire_now
    console.grant_auto_policy
  )
  @settings_tools ~w(console.set_secret console.clear_secret console.reveal_secret)
  @email_reconciliation_tools ~w(console.reconcile_email_send)
  @contact_tools ~w(
    console.add_contact_messaging_endpoint
    console.add_contact_messaging_endpoints
  )
  @beeper_writer_tools ~w(console.release_beeper_writer)
  @inline_tools @automation_tools ++
                  @settings_tools ++
                  @email_reconciliation_tools ++
                  @contact_tools ++
                  @beeper_writer_tools
  @contact_batch_review_limit 8
  @contact_batch_addition_limit 4
  @unsafe_display_characters ~r/[\x{0000}-\x{0008}\x{000B}\x{000C}\x{000E}-\x{001F}\x{007F}-\x{009F}\x{00AD}\x{061C}\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}\x{2066}-\x{2069}\x{FEFF}\x{E0000}-\x{E007F}]/u

  def automation_tool?(tool), do: tool in @automation_tools
  def setting_tool?(tool), do: tool in @settings_tools
  def email_reconciliation_tool?(tool), do: tool in @email_reconciliation_tools
  def contact_tool?(tool), do: tool in @contact_tools
  def beeper_writer_tool?(tool), do: tool in @beeper_writer_tools

  @doc "Returns whether the inbox has a dedicated exact review for this tool."
  def reviewable_tool?(tool),
    do:
      automation_tool?(tool) or email_reconciliation_tool?(tool) or contact_tool?(tool) or
        beeper_writer_tool?(tool) or tool == "console.reveal_secret"

  @doc "Returns whether a Console-originated sensitive action uses the in-place review."
  def inline_approval?(tool, _payload), do: tool in @inline_tools

  def summary(tool, payload) do
    review = review(tool, payload)
    "#{display_text(review.operation)} #{display_text(review.subject)}"
  end

  def success_message("cron.schedule_create", payload, _outcome) do
    definition = payload["job"] || %{}
    name = display_text(definition["name"] || "task")
    ~s(Task "#{name}" created#{if(enabled?(definition), do: " and enabled", else: "")}.)
  end

  def success_message("cron.schedule_update", payload, _outcome) do
    update_success("Task", payload["expected"], payload["desired"])
  end

  def success_message("cron.schedule_delete", payload, _outcome) do
    name = display_text(get_in(payload, ["expected", "name"]) || "task")
    ~s(Task "#{name}" deleted.)
  end

  def success_message("cron.schedule_run_now", payload, _outcome) do
    name = display_text(get_in(payload, ["expected", "name"]) || "task")
    ~s(Task "#{name}" approved and queued.)
  end

  def success_message("trigger.create", payload, _outcome) do
    definition = payload["trigger"] || %{}
    name = display_text(definition["name"] || "trigger")

    ~s(Trigger "#{name}" created#{if(enabled?(definition), do: " and enabled", else: "")}.)
  end

  def success_message("trigger.update", payload, _outcome) do
    update_success("Trigger", payload["expected"], payload["desired"])
  end

  def success_message("trigger.delete", payload, _outcome) do
    name = display_text(get_in(payload, ["expected", "name"]) || "trigger")
    ~s(Trigger "#{name}" deleted.)
  end

  def success_message("trigger.fire_now", payload, outcome) do
    name = display_text(get_in(payload, ["expected", "name"]) || "trigger")

    status =
      if(is_map(outcome), do: outcome["status"] || "completed", else: "completed")
      |> display_text()

    ~s(Trigger "#{name}" test fire finished: #{status}.)
  end

  def success_message("console.grant_auto_policy", payload, outcome) do
    count =
      cond do
        is_map(outcome) and is_integer(outcome["created"]) -> outcome["created"]
        is_list(payload["grants"]) -> length(payload["grants"])
        is_list(payload["tools"]) -> length(payload["tools"])
        is_binary(payload["tool"]) -> 1
        true -> 0
      end

    "#{count} automation #{policy_word(count)} activated."
  end

  def success_message("console.set_secret", payload, _outcome) do
    "#{setting_label(payload)} saved and applied."
  end

  def success_message("console.clear_secret", payload, _outcome) do
    "#{setting_label(payload)} cleared; the reviewed fallback is now active."
  end

  def success_message("console.reveal_secret", payload, _outcome) do
    "#{setting_label(payload)} copy authorized in the originating Settings tab for 30 seconds."
  end

  def success_message(
        "console.reconcile_email_send",
        %{"resolution" => "delivered"},
        _outcome
      ),
      do: "Email delivery recorded as delivered."

  def success_message(
        "console.reconcile_email_send",
        %{"resolution" => "not_delivered"},
        _outcome
      ),
      do: "Email delivery recorded as not delivered."

  def success_message("console.add_contact_messaging_endpoint", _payload, outcome) do
    cond do
      is_map(outcome) and outcome["already_present"] == true ->
        "That messaging contact point was already present in CardDAV."

      is_map(outcome) and is_integer(outcome["addition_count"]) ->
        count = outcome["addition_count"]
        "#{count} CardDAV #{pluralize(count, "contact point")} added."

      true ->
        "Messaging contact point added to CardDAV."
    end
  end

  def success_message("console.add_contact_messaging_endpoints", payload, outcome) do
    case contact_batch_completion(payload, outcome) do
      {:ok, counts} ->
        present_verb = if counts.already_present == 1, do: "was", else: "were"

        "#{counts.updated} of #{counts.contacts} CardDAV #{pluralize(counts.contacts, "contact")} updated; " <>
          "#{counts.already_present} #{present_verb} already present. " <>
          "#{counts.additions} messaging #{pluralize(counts.additions, "contact point")} added from " <>
          "#{counts.identities} linked #{identity_word(counts.identities)}."

      :error ->
        incomplete_contact_batch_message(outcome)
    end
  end

  def success_message("console.release_beeper_writer", _payload, _outcome) do
    "Beeper writer lease released. A compatible Companion can now acquire it."
  end

  def success_message(_tool, _payload, _outcome), do: "Approved and applied."

  def success_notice(tool, payload, outcome) do
    {success_level(tool, payload, outcome), success_message(tool, payload, outcome)}
  end

  @doc "Escape invisible direction/control characters for display without mutating stored bytes."
  def safe_display_text(value), do: display_text(value)

  attr :request_id, :string, required: true
  attr :tool, :string, required: true
  attr :payload, :map, required: true

  def approval_review(assigns) do
    review = review(assigns.tool, assigns.payload)

    assigns =
      assigns
      |> assign(:review, review)
      |> assign(:contact_batch_rows, Map.get(review, :contact_batch_rows, []))
      |> assign(
        :contact_batch_complete_rows,
        Map.get(review, :contact_batch_complete_rows, [])
      )
      |> assign(:contact_batch_total, Map.get(review, :contact_batch_total, 0))
      |> assign(:contact_batch_hidden, Map.get(review, :contact_batch_hidden, 0))

    ~H"""
    <div id={"approval-review-#{@request_id}"} class="mt-3 text-[11.5px]">
      <div class="grid grid-cols-1 sm:grid-cols-2 gap-[8px]">
        <div>
          <span class="faint">change</span>
          <div class="font-bold" style="color:var(--ink-2);overflow-wrap:anywhere">
            <bdi dir="auto">{display_text(@review.operation)} {display_text(@review.subject)}</bdi>
          </div>
        </div>
        <div>
          <span class="faint">bound action</span>
          <div class="mono" style="color:var(--ink-2);overflow-wrap:anywhere">
            <bdi dir="auto">{display_text(@review.action)}</bdi>
          </div>
        </div>
        <div :if={@review.cadence}>
          <span class="faint">{@review.cadence_label}</span>
          <div class="mono" style="color:var(--ink-2);overflow-wrap:anywhere">
            <bdi dir="auto">{display_text(@review.cadence)}</bdi>
          </div>
        </div>
        <div :if={@review.payload_size}>
          <span class="faint">{@review.payload_label}</span>
          <div style="color:var(--ink-2)">{@review.payload_size}</div>
        </div>
      </div>

      <div
        :if={@contact_batch_rows != []}
        id={"approval-review-#{@request_id}-contact-batch"}
        class="tc-card mt-3"
        data-contact-batch-review
      >
        <div class="tc-row-head">reviewed contact updates</div>
        <div role="list" aria-label="Reviewed CardDAV contact updates">
          <div
            :for={row <- @contact_batch_rows}
            role="listitem"
            class="grid grid-cols-1 sm:grid-cols-[minmax(0,0.8fr)_minmax(0,1.2fr)] gap-[8px] p-3 border-t"
            data-contact-review-row
          >
            <div>
              <span class="faint">contact</span>
              <div
                class="font-bold"
                style="color:var(--ink-2);overflow-wrap:anywhere"
                data-contact-review-name
              >
                <bdi dir="auto">{row.contact}</bdi>
              </div>
              <div class="mono faint" data-contact-review-networks>
                <bdi dir="auto">{Enum.join(row.networks, " · ")}</bdi>
              </div>
            </div>
            <div data-contact-review-additions>
              <span class="faint">additions</span>
              <div :for={addition <- row.additions} style="overflow-wrap:anywhere">
                <bdi dir="auto">{contact_addition_label(addition)}</bdi>
              </div>
              <div :if={row.hidden_additions > 0} class="faint" data-contact-addition-overflow>
                +{row.hidden_additions} more {pluralize(row.hidden_additions, "addition")}
              </div>
            </div>
          </div>
        </div>
        <p
          :if={@contact_batch_hidden > 0}
          class="tc-note p-3 border-t"
          style="margin:0"
          data-contact-review-overflow
        >
          Showing {@contact_batch_total - @contact_batch_hidden} of {@contact_batch_total} contact updates.
        </p>
      </div>

      <details
        :if={@contact_batch_complete_rows != []}
        id={"approval-review-#{@request_id}-contact-batch-exact"}
        class="tc-acc mt-3"
        data-contact-batch-exact-review
      >
        <summary
          id={"approval-review-#{@request_id}-contact-batch-exact-summary"}
          class="font-bold"
          style="color:var(--ink-2)"
          aria-controls={"approval-review-#{@request_id}-contact-batch-exact-content"}
        >
          <span class="tc-caret">▸</span>
          exact staged details · all {@contact_batch_total} changed contacts
        </summary>
        <div
          id={"approval-review-#{@request_id}-contact-batch-exact-content"}
          class="mt-3"
          role="region"
          aria-labelledby={"approval-review-#{@request_id}-contact-batch-exact-summary"}
        >
          <p class="tc-note mb-3">
            Complete review of every changed contact and every staged messaging addition.
          </p>
          <div role="list" aria-label="Complete reviewed CardDAV contact updates">
            <div
              :for={{row, index} <- Enum.with_index(@contact_batch_complete_rows, 1)}
              id={"approval-review-#{@request_id}-contact-batch-exact-row-#{index}"}
              role="listitem"
              class="grid grid-cols-1 sm:grid-cols-[minmax(0,0.8fr)_minmax(0,1.2fr)] gap-[8px] p-3 border-t"
              data-contact-exact-review-row
            >
              <div>
                <span class="faint">contact</span>
                <div
                  class="font-bold"
                  style="color:var(--ink-2);overflow-wrap:anywhere"
                  data-contact-exact-review-name
                >
                  <bdi dir="auto">{row.contact}</bdi>
                </div>
                <div class="mono faint" data-contact-exact-review-networks>
                  <bdi dir="auto">{Enum.join(row.networks, " · ")}</bdi>
                </div>
              </div>
              <div data-contact-exact-review-additions>
                <span class="faint">additions</span>
                <div :for={addition <- row.additions} style="overflow-wrap:anywhere">
                  <bdi dir="auto">{contact_addition_label(addition)}</bdi>
                </div>
              </div>
            </div>
          </div>
        </div>
      </details>

      <p
        :if={@review.authority_note}
        class="mt-3"
        style="color:var(--amber);font-weight:700"
        role="note"
      >
        {@review.authority_note}
      </p>

      <details :if={@review.exact? && @contact_batch_complete_rows == []} class="tc-acc mt-3">
        <summary class="font-bold" style="color:var(--ink-2)">
          <span class="tc-caret">▸</span> exact staged details
        </summary>
        <div class="mt-3">
          <div :if={@review.targets != []} class="mb-3">
            <div class="faint">exact delegated-policy targets</div>
            <pre class="tc-approval-exact"><bdi dir="ltr">{display_text(Enum.join(@review.targets, "\n"))}</bdi></pre>
          </div>

          <div :if={@review.before} class="mb-3">
            <div class="faint">{exact_detail_label(@tool, :before)}</div>
            <pre class="tc-approval-exact"><bdi dir="ltr">{display_text(pretty_json(@review.before))}</bdi></pre>
          </div>

          <div :if={@review.after} class="mb-3">
            <div class="faint">{exact_detail_label(@tool, :after)}</div>
            <pre class="tc-approval-exact"><bdi dir="ltr">{display_text(pretty_json(@review.after))}</bdi></pre>
          </div>

          <div :if={is_binary(@review.rendered)} class="mb-3">
            <div class="faint">{@review.payload_label}</div>
            <pre class="tc-approval-exact"><bdi dir="auto">{display_text(@review.rendered)}</bdi></pre>
          </div>

          <div :if={@review.grants != []}>
            <div class="faint">delegated policies</div>
            <pre class="tc-approval-exact"><bdi dir="ltr">{display_text(pretty_json(@review.grants))}</bdi></pre>
          </div>
        </div>
      </details>
    </div>
    """
  end

  attr :approval, :map, required: true
  attr :ready?, :boolean, required: true
  attr :busy?, :boolean, required: true
  attr :error, :string, default: nil
  attr :return_focus, :string, default: nil
  attr :fallback_focus, :string, default: nil
  attr :review_request_id, :string, default: nil

  def inline_approval_dialog(assigns) do
    ~H"""
    <div
      id="automation-approval-dialog"
      class="tc-modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-labelledby="automation-approval-title"
      aria-describedby="automation-approval-description"
      aria-busy={to_string(@busy?)}
      data-busy={to_string(@busy?)}
      data-return-focus={@return_focus}
      data-fallback-focus={@fallback_focus}
      phx-hook=".InlineApprovalDialog"
    >
      <div class="tc-modal" tabindex="-1" data-dialog-panel>
        <div class="tc-modal-head">
          <div>
            <div class="tc-row-head" style="background:transparent;border:0;padding:0 0 5px">
              {approval_category(@approval.tool)}
            </div>
            <h2 id="automation-approval-title" class="text-[16px] font-extrabold">
              approve this exact change
            </h2>
          </div>
          <span class="tc-pill tc-pill-idle">pending</span>
        </div>

        <div class="tc-modal-body">
          <p id="automation-approval-description" class="tc-note mb-3">
            {inline_approval_description(@approval.tool)}
          </p>

          <.approval_review
            request_id={@review_request_id || @approval.id}
            tool={@approval.tool}
            payload={@approval.payload}
          />

          <div
            id="automation-approval-status"
            class="tc-scope-review-status"
            role="status"
            aria-live="polite"
          >
            <%= cond do %>
              <% @busy? -> %>
                waiting for your passkey…
              <% @ready? -> %>
                review hold complete · passkey ready
              <% true -> %>
                review hold · passkey ready in a moment
            <% end %>
          </div>

          <div :if={@error} id="automation-approval-error" class="tc-scope-review-error" role="alert">
            {@error}
          </div>
        </div>

        <div class="tc-modal-actions">
          <button
            id="automation-approval-later"
            type="button"
            class="tc-btn tc-btn-sm"
            phx-click="close_inline_approval"
            disabled={@busy?}
          >
            approve later
          </button>
          <.link
            :if={!@busy? and @approval.tool == "console.reveal_secret"}
            href="/approvals"
            target="_blank"
            rel="noopener noreferrer"
            class="tc-btn tc-btn-sm"
          >
            open approvals inbox
          </.link>
          <.link
            :if={!@busy? and @approval.tool != "console.reveal_secret"}
            navigate="/approvals"
            class="tc-btn tc-btn-sm"
          >
            open approvals inbox
          </.link>
          <button
            id="automation-approval-cancel"
            type="button"
            class="tc-btn tc-btn-sm tc-btn-danger"
            phx-click="discard_inline_approval"
            phx-value-id={@approval.id}
            disabled={@busy?}
            data-confirm={inline_approval_discard_confirmation(@approval.tool)}
          >
            discard request
          </button>
          <button
            id="automation-approval-confirm"
            type="button"
            class="tc-btn tc-btn-sm tc-btn-primary"
            phx-click="inline_approval_begin"
            phx-value-id={@approval.id}
            phx-disable-with="waiting for passkey…"
            disabled={!@ready? or @busy?}
          >
            approve now · passkey
          </button>
        </div>
      </div>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".InlineApprovalDialog">
      export default {
        mounted() {
          this.isDestroyed = false
          this.abortController = null
          this.ceremonyTimer = null
          this.previousBodyOverflow = document.body.style.overflow
          document.body.style.overflow = "hidden"

          const toBuf = (s) => {
            s = s.replace(/-/g, "+").replace(/_/g, "/")
            const pad = s.length % 4
            if (pad) s += "=".repeat(4 - pad)
            const bin = atob(s)
            const arr = new Uint8Array(bin.length)
            for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i)
            return arr.buffer
          }

          const toB64 = (buf) => {
            const bytes = new Uint8Array(buf)
            let bin = ""
            for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i])
            return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
          }

          this.focusables = () => Array.from(this.el.querySelectorAll(
            "a[href], button:not(:disabled), [tabindex]:not([tabindex='-1'])"
          ))

          this.focusInside = () => {
            const primary = this.el.querySelector("#automation-approval-confirm:not(:disabled)")
            const active = document.activeElement
            if (active && this.el.contains(active) && !active.disabled) return
            ;(primary || this.focusables()[0] || this.el.querySelector("[data-dialog-panel]"))?.focus()
          }

          this.onKeydown = (event) => {
            event.stopPropagation()
            if (event.key === "Escape") {
              event.preventDefault()
              if (this.el.dataset.busy !== "true") this.pushEvent("close_inline_approval", {})
              return
            }
            if (event.key !== "Tab") return
            const items = this.focusables()
            if (items.length === 0) {
              event.preventDefault()
              return
            }
            const first = items[0], last = items[items.length - 1]
            const activeIndex = items.indexOf(document.activeElement)
            if (event.shiftKey && (document.activeElement === first || activeIndex === -1)) {
              event.preventDefault()
              last.focus()
            } else if (!event.shiftKey && (document.activeElement === last || activeIndex === -1)) {
              event.preventDefault()
              first.focus()
            }
          }

          this.el.addEventListener("keydown", this.onKeydown)

          requestAnimationFrame(() => this.focusInside())

          this.handleEvent("inline-approval-webauthn-get", async (opts) => {
            const request = {
              request_id: opts.request_id,
              ceremony_nonce: opts.ceremony_nonce,
            }

            this.abortController?.abort()
            if (this.ceremonyTimer) clearTimeout(this.ceremonyTimer)
            const controller = window.AbortController ? new AbortController() : null
            this.abortController = controller
            this.ceremonyTimer = window.setTimeout(
              () => controller?.abort(),
              (opts.timeout || 120000) + 1000
            )

            try {
              if (!window.PublicKeyCredential) {
                this.pushEvent("inline_approval_error", {
                  ...request,
                  message: "This browser has no WebAuthn support",
                })
                return
              }

              const publicKey = {
                challenge: toBuf(opts.challenge),
                rpId: opts.rpId,
                userVerification: opts.userVerification,
                timeout: opts.timeout,
                allowCredentials: (opts.allowCredentials || []).map((credential) => ({
                  type: "public-key",
                  id: toBuf(credential.id),
                })),
              }

              const getOptions = {publicKey}
              if (controller) getOptions.signal = controller.signal
              const credential = await navigator.credentials.get(getOptions)

              this.pushEvent("inline_approval_complete", {
                ...request,
                credential_id: toB64(credential.rawId),
                authenticator_data: toB64(credential.response.authenticatorData),
                signature: toB64(credential.response.signature),
                client_data_json: toB64(credential.response.clientDataJSON),
              })
            } catch (error) {
              if (this.isDestroyed && error?.name === "AbortError") return
              this.pushEvent("inline_approval_error", {
                ...request,
                message: error?.name === "AbortError"
                  ? "the passkey request timed out or was cancelled"
                  : ((error && error.message) || String(error)),
              })
            } finally {
              if (this.ceremonyTimer) clearTimeout(this.ceremonyTimer)
              this.ceremonyTimer = null
              if (this.abortController === controller) this.abortController = null
            }
          })
        },

        updated() {
          if (this.el.dataset.busy !== "true") this.abortController?.abort()
          requestAnimationFrame(() => this.focusInside?.())
        },

        destroyed() {
          this.isDestroyed = true
          if (this.ceremonyTimer) clearTimeout(this.ceremonyTimer)
          this.abortController?.abort()
          this.el.removeEventListener("keydown", this.onKeydown)
          document.body.style.overflow = this.previousBodyOverflow
          const selector = this.el.dataset.returnFocus
          const fallback = this.el.dataset.fallbackFocus
          requestAnimationFrame(() => {
            const target = selector && document.querySelector(selector)
            const fallbackTarget = fallback && document.querySelector(fallback)
            ;(target || fallbackTarget)?.focus()
          })
        },
      }
    </script>
    """
  end

  defp inline_approval_description("console.add_contact_messaging_endpoint") do
    "The local CRM link is already confirmed. Nothing has been added to Contacts yet. A fresh passkey applies only this exact staged CardDAV addition."
  end

  defp inline_approval_description("console.add_contact_messaging_endpoints") do
    "The local CRM links are already confirmed. Nothing has been added to Contacts yet. A fresh passkey applies only these exact staged CardDAV additions."
  end

  defp inline_approval_description("console.release_beeper_writer") do
    "Nothing has changed yet. A fresh passkey releases only the exact current writer lease. It does not select another Mac; the next compatible Companion to acquire the lease becomes its holder."
  end

  defp inline_approval_description("console.reveal_secret") do
    "Nothing will be changed or rotated. A fresh passkey authorizes one short-lived copy in this connected Settings tab. The token is not stored in the approval request or result; keep this tab open if you approve from the inbox."
  end

  defp inline_approval_description(_tool) do
    "Nothing has changed yet. A fresh passkey applies only this exact staged action."
  end

  defp inline_approval_discard_confirmation("console.add_contact_messaging_endpoint") do
    "Discard this pending Contacts addition? The local CRM link will remain confirmed; no CardDAV addition will be made."
  end

  defp inline_approval_discard_confirmation("console.add_contact_messaging_endpoints") do
    "Discard these pending Contacts additions? The local CRM links will remain confirmed; no CardDAV additions will be made."
  end

  defp inline_approval_discard_confirmation("console.release_beeper_writer") do
    "Discard this pending writer release? The current lease will remain unchanged."
  end

  defp inline_approval_discard_confirmation("console.reveal_secret") do
    "Discard this pending token copy? The stored token will remain unchanged."
  end

  defp inline_approval_discard_confirmation(_tool) do
    "Discard this pending change? Nothing has changed yet."
  end

  defp review("console.grant_auto_policy", payload) do
    grants = normalized_grants(payload)
    count = length(grants)

    %{
      operation: "Activate",
      subject: "#{count} delegated #{policy_word(count)}",
      action: grants |> Enum.map(& &1["tool"]) |> Enum.reject(&is_nil/1) |> Enum.join(", "),
      cadence_label: "connection",
      cadence: payload["connection_id"],
      payload_label: "policy bounds",
      payload_size: "#{count} sensitive #{pluralize(count, "tool")}",
      targets: [],
      before: nil,
      after: nil,
      rendered: nil,
      grants: grants,
      authority_note: policy_authority_note(grants),
      exact?: grants != []
    }
  end

  defp review("console.reveal_secret", payload) do
    %{
      operation: "Authorize one-time copy",
      subject: setting_label(payload),
      action: setting_key(payload),
      cadence_label: "delivery boundary",
      cadence: "originating Settings tab · same Console session · 30 seconds",
      payload_label: "bound stored credential",
      payload_size: nil,
      targets: [],
      before: nil,
      after: Map.take(payload, ["context", "key", "expected_revision"]),
      rendered: nil,
      grants: [],
      authority_note:
        "Authorizes one copy of the existing stored value; it does not rotate or change the token. Disconnect, expiry, redemption, or revision drift fails closed.",
      exact?: true
    }
  end

  defp review("console.set_secret", payload) do
    value = payload["value"]

    %{
      operation: "Change setting",
      subject: setting_label(payload),
      action: setting_key(payload),
      cadence_label: "new value",
      cadence: setting_value(payload, value),
      payload_label: "exact setting",
      payload_size: nil,
      targets: [],
      before: nil,
      after: Map.take(payload, ["context", "key", "value", "expected_revision"]),
      rendered: nil,
      grants: [],
      authority_note: setting_authority_note(payload, :set),
      exact?: true
    }
  end

  defp review("console.clear_secret", payload) do
    %{
      operation: "Clear setting override",
      subject: setting_label(payload),
      action: setting_key(payload),
      cadence_label: "reviewed fallback",
      cadence: setting_value(payload, payload["fallback"]),
      payload_label: "exact setting",
      payload_size: nil,
      targets: [],
      before: nil,
      after: Map.take(payload, ["context", "key", "fallback", "expected_revision"]),
      rendered: nil,
      grants: [],
      authority_note: setting_authority_note(payload, :clear),
      exact?: true
    }
  end

  defp review("console.reconcile_email_send", payload) do
    expected = payload["expected"] || %{}
    resolution = payload["resolution"]

    %{
      operation: email_resolution_operation(resolution),
      subject: quoted_subject(expected["subject"]),
      action: expected["message_id"] || "—",
      cadence_label: "recipients",
      cadence: display_recipients(expected["recipients"]),
      payload_label: "claim time",
      payload_size: claimed_time(expected["claimed_at"]),
      targets: [],
      before: expected,
      after: Map.take(payload, ["client_request_id", "resolution", "created_by"]),
      rendered: nil,
      grants: [],
      authority_note: email_resolution_authority_note(resolution),
      exact?: true
    }
  end

  defp review("console.add_contact_messaging_endpoint", payload) do
    additions = safe_contact_additions(payload["additions"])
    contact = display_text(payload["contact"] || "CardDAV contact")
    network = contact_service(payload["network"])

    %{
      operation: "Add messaging contact point",
      subject: contact,
      action: additions_summary(additions, network),
      cadence_label: "destination",
      cadence: "CardDAV",
      payload_label: "reviewed additions",
      payload_size: "#{length(additions)} #{pluralize(length(additions), "contact point")}",
      targets: [],
      before: nil,
      after: nil,
      rendered: nil,
      grants: [],
      authority_note:
        "This writes only the listed additions to the CardDAV contact. Existing contact fields are preserved. Reconsidering the local CRM link later will not remove these CardDAV entries.",
      exact?: false
    }
  end

  defp review("console.add_contact_messaging_endpoints", payload) do
    rows = contact_batch_rows(payload)
    visible_rows = compact_contact_batch_rows(rows)
    counts = contact_batch_review_counts(payload, rows)

    %{
      operation: "Add messaging contact points",
      subject: "#{counts.contacts} CardDAV #{pluralize(counts.contacts, "contact")}",
      action:
        "#{counts.additions} #{pluralize(counts.additions, "addition")} across " <>
          "#{counts.to_update} #{pluralize(counts.to_update, "contact")}",
      cadence_label: "destination",
      cadence: "CardDAV",
      payload_label: "batch scope",
      payload_size:
        "#{counts.identities} linked #{identity_word(counts.identities)} · " <>
          "#{counts.already_present} already present",
      targets: [],
      before: nil,
      after: nil,
      rendered: nil,
      grants: [],
      contact_batch_rows: visible_rows,
      contact_batch_complete_rows: rows,
      contact_batch_total: length(rows),
      contact_batch_hidden: max(length(rows) - length(visible_rows), 0),
      authority_note:
        "This writes only the listed additions to the reviewed CardDAV contacts. Existing contact fields are preserved, and contacts that already contain every reviewed point are left unchanged. Reconsidering a local CRM link later will not remove these CardDAV entries.",
      exact?: rows != []
    }
  end

  defp review("console.release_beeper_writer", payload) do
    epoch = payload["reviewed_writer_epoch"]
    revision = payload["expected_revision"]

    %{
      operation: "Release writer lease",
      subject: "current Beeper upload holder",
      action: "Beeper chat metadata upload ownership",
      cadence_label: "writer epoch",
      cadence: if(is_integer(epoch), do: Integer.to_string(epoch), else: "unavailable"),
      payload_label: "state revision",
      payload_size:
        if(is_integer(revision), do: Integer.to_string(revision), else: "unavailable"),
      targets: [],
      before: nil,
      after:
        Map.take(payload, [
          "expected_revision",
          "reviewed_writer_epoch"
        ]),
      rendered: nil,
      grants: [],
      authority_note:
        "This ends the current upload lease without revealing the holder's installation identity. It does not reveal or transfer a credential, and it does not choose the next writer. A compatible Companion may acquire the released lease.",
      exact?: true
    }
  end

  defp review(tool, payload) do
    before = payload["expected"]
    after_definition = automation_after(tool, payload, before)
    fire = payload["fire"] || %{}

    action_definition =
      if tool in ["cron.schedule_delete", "trigger.delete"],
        do: before,
        else: after_definition || before

    rendered = automation_payload(tool, payload, after_definition, before)

    %{
      operation: operation(tool, before, after_definition),
      subject: subject(action_definition),
      action: automation_action(fire["action"], action_definition),
      cadence_label: cadence_label(action_definition),
      cadence: cadence(action_definition),
      payload_label:
        if(tool == "trigger.fire_now", do: "exact rendered payload", else: "payload"),
      payload_size: payload_size(rendered),
      targets: payload["targets"] || [],
      before: before,
      after: after_definition,
      rendered: rendered,
      grants: [],
      authority_note: authority_note(tool, after_definition),
      exact?:
        before != nil or after_definition != nil or is_binary(rendered) or
          (payload["targets"] || []) != []
    }
  end

  defp operation("cron.schedule_create", _before, desired),
    do: create_operation("Create task", desired)

  defp operation("cron.schedule_update", before, desired),
    do: update_operation("task", before, desired)

  defp operation("cron.schedule_delete", _before, _after), do: "Delete task"
  defp operation("cron.schedule_run_now", _before, _after), do: "Run task now"

  defp operation("trigger.create", _before, desired),
    do: create_operation("Create trigger", desired)

  defp operation("trigger.update", before, desired),
    do: update_operation("trigger", before, desired)

  defp operation("trigger.delete", _before, _after), do: "Delete trigger"
  defp operation("trigger.fire_now", _before, _after), do: "Test-fire trigger"
  defp operation(tool, _before, _after), do: tool

  defp create_operation(label, definition) do
    if enabled?(definition), do: "#{label} enabled", else: "#{label} disabled"
  end

  defp update_operation(noun, before, desired) do
    cond do
      not enabled?(before) and enabled?(desired) -> "Enable #{noun}"
      enabled?(before) and not enabled?(desired) -> "Disable #{noun}"
      true -> "Update #{noun}"
    end
  end

  defp update_success(noun, before, desired) do
    name =
      display_text(
        map_value(desired, "name") || map_value(before, "name") || String.downcase(noun)
      )

    cond do
      not enabled?(before) and enabled?(desired) -> ~s(#{noun} "#{name}" enabled.)
      enabled?(before) and not enabled?(desired) -> ~s(#{noun} "#{name}" disabled.)
      true -> ~s(#{noun} "#{name}" updated.)
    end
  end

  defp subject(%{"agent" => agent, "name" => name}), do: ~s("#{name}" · #{agent})
  defp subject(%{"name" => name}), do: ~s("#{name}")
  defp subject(%{"id" => id}), do: "##{id}"
  defp subject(_definition), do: ""

  defp cadence_label(%{"agent" => _agent}), do: "schedule"
  defp cadence_label(%{"kind" => _kind}), do: "rule"
  defp cadence_label(_definition), do: nil

  defp cadence(%{"schedule_kind" => "cron"} = definition),
    do: "#{definition["cron_expr"]} · #{definition["timezone"] || "UTC"}"

  defp cadence(%{"cron" => cron} = definition) when is_binary(cron),
    do: "#{cron} · #{definition["timezone"] || "UTC"}"

  defp cadence(%{"run_at" => run_at}) when is_binary(run_at), do: "once · #{run_at}"

  defp cadence(%{"kind" => "condition"} = definition) do
    "#{definition["metric"]} #{definition["op"]} #{definition["threshold"]} · poll #{definition["poll_interval_minutes"]}m"
  end

  defp cadence(%{"kind" => "event"} = definition) do
    filters = List.wrap(definition["filters"])
    "#{definition["event_topic"]} · #{length(filters)} #{pluralize(length(filters), "filter")}"
  end

  defp cadence(_definition), do: nil

  defp authority_note(tool, definition) do
    cond do
      tool in ["cron.schedule_create", "cron.schedule_update"] and recurring_cron?(definition) and
          enabled?(definition) ->
        "Standing authority: future scheduled fires may run this bound action without another passkey. A delegated management-action count cap does not limit those future fires."

      tool in ["trigger.create", "trigger.update"] and enabled?(definition) and
          map_value(definition, "kind") == "condition" ->
        "Standing authority: future matching metric evaluations may run this bound action without another passkey. A delegated management-action count cap does not limit those future evaluations."

      tool in ["trigger.create", "trigger.update"] and enabled?(definition) ->
        "Standing authority: future matching events may run this bound action without another passkey. A delegated management-action count cap does not limit those future fires."

      tool in ["cron.schedule_create", "cron.schedule_update"] and enabled?(definition) ->
        "Scheduled authority: this task may run once without another passkey at the approved time."

      true ->
        nil
    end
  end

  defp recurring_cron?(definition) when is_map(definition) do
    definition["schedule_kind"] == "cron" or is_binary(definition["cron"]) or
      is_binary(definition["cron_expr"])
  end

  defp recurring_cron?(_definition), do: false

  defp normalized_grants(%{"grants" => grants}) when is_list(grants), do: grants

  defp normalized_grants(payload) do
    shared = Map.take(payload, ["constraints", "expires_at"])
    tools = payload["tools"] || List.wrap(payload["tool"])
    Enum.map(tools, &Map.put(shared, "tool", &1))
  end

  defp policy_authority_note(grants) do
    expiries = Enum.map(grants, & &1["expires_at"])

    cond do
      Enum.all?(expiries, &is_nil/1) ->
        "Standing authority: these policies do not expire. Configured constraints still apply, but a grant without constraints is unbounded until you revoke it."

      Enum.any?(expiries, &is_nil/1) ->
        "Standing authority: any grant without an expiry remains active until revoked; the others end at their reviewed timestamps."

      true ->
        "Standing authority: these tools may run without another passkey until their reviewed expiry or earlier revocation."
    end
  end

  defp setting_authority_note(%{"context" => "environment", "key" => "local_tz"}, _kind) do
    "Applies immediately after approval and changes local-day semantics. Approval-policy daily caps remain on UTC."
  end

  defp setting_authority_note(
         %{"context" => "environment", "key" => "location_backfill_floor"},
         :set
       ) do
    "Sets how far back the historical location backfill walks. Approval starts a scheduled worker that reads older CalDAV windows and geocodes their events for as long as it takes to reach the present, and rewrites derived location hours across that range. Manual corrections and live observations are never replaced."
  end

  defp setting_authority_note(
         %{"context" => "environment", "key" => "location_backfill_floor"},
         :clear
       ) do
    "Removes the encrypted override after approval and activates the exact reviewed environment/default fallback. The historical walk stops only if that fallback is unset; otherwise it continues from the fallback date."
  end

  defp setting_authority_note(
         %{"context" => "email", "key" => "allowed_recipients"},
         _kind
       ) do
    "Global send boundary: an empty list allows any syntactically valid recipient; a non-empty list restricts sends to the reviewed exact addresses and domains. Existing delegated email policies may auto-execute only within this boundary and cannot expand it."
  end

  defp setting_authority_note(_payload, :set) do
    "Applies immediately after approval. For a credential destination, stored credentials may then be sent to this reviewed endpoint."
  end

  defp setting_authority_note(_payload, :clear) do
    "Removes the encrypted override after approval and immediately activates the exact reviewed environment/default fallback."
  end

  defp automation_after("cron.schedule_create", payload, _before), do: payload["job"]
  defp automation_after("trigger.create", payload, _before), do: payload["trigger"]
  defp automation_after("cron.schedule_update", payload, _before), do: payload["desired"]
  defp automation_after("trigger.update", payload, _before), do: payload["desired"]

  defp automation_after(tool, _payload, _before)
       when tool in ["cron.schedule_delete", "trigger.delete"],
       do: %{"deleted" => true}

  defp automation_after(_tool, _payload, _before), do: nil

  defp automation_payload("trigger.fire_now", payload, _after, _before),
    do: get_in(payload, ["fire", "rendered"])

  defp automation_payload(_tool, _payload, after_definition, before) do
    map_value(after_definition, "payload") ||
      map_value(after_definition, "payload_template") ||
      map_value(before, "payload") || map_value(before, "payload_template")
  end

  defp automation_action(fire_action, definition) do
    name = fire_action || map_value(definition, "action")
    kind = map_value(definition, "action_kind")
    fingerprint = map_value(definition, "action_fingerprint")

    cond do
      is_binary(name) and is_binary(kind) and is_binary(fingerprint) ->
        "#{name} · #{kind} · sha256:#{compact_fingerprint(fingerprint)}"

      is_binary(name) ->
        name

      true ->
        "—"
    end
  end

  defp payload_size(nil), do: nil
  defp payload_size(payload) when is_binary(payload), do: "#{byte_size(payload)} exact bytes"
  defp payload_size(_payload), do: nil

  defp compact_fingerprint(fingerprint) when byte_size(fingerprint) > 16,
    do: binary_part(fingerprint, 0, 12) <> "…"

  defp compact_fingerprint(fingerprint), do: fingerprint

  defp enabled?(definition) when is_map(definition),
    do: Map.get(definition, "enabled", true) not in [false, 0]

  defp enabled?(_definition), do: false

  defp map_value(map, key) when is_map(map), do: map[key]
  defp map_value(_map, _key), do: nil

  defp approval_category(tool) do
    cond do
      setting_tool?(tool) -> "SETTING APPROVAL"
      email_reconciliation_tool?(tool) -> "EMAIL DELIVERY APPROVAL"
      contact_tool?(tool) -> "CONTACT APPROVAL"
      beeper_writer_tool?(tool) -> "DATA SOURCE APPROVAL"
      true -> "AUTOMATION APPROVAL"
    end
  end

  defp safe_contact_additions(additions) when is_list(additions) do
    additions
    |> Enum.flat_map(fn
      addition when is_map(addition) ->
        kind = display_text(addition["kind"] || "contact point")
        service = display_text(addition["service"] || "")
        value = display_text(addition["value"] || "")

        if value == "" do
          []
        else
          [%{kind: kind, service: service, value: value}]
        end

      _ ->
        []
    end)
  end

  defp safe_contact_additions(_additions), do: []

  defp contact_batch_rows(payload) do
    networks_by_identity = contact_networks_by_identity(payload["identities"])

    payload["cards"]
    |> list_or_empty()
    |> Enum.flat_map(fn
      card when is_map(card) ->
        additions = safe_contact_additions(card["additions"])

        [
          %{
            contact: display_text(card["contact"] || "Unnamed contact"),
            networks: contact_batch_networks(card, networks_by_identity, additions),
            additions: additions,
            hidden_additions: 0
          }
        ]

      _invalid ->
        []
    end)
  end

  defp compact_contact_batch_rows(rows) do
    rows
    |> Enum.take(@contact_batch_review_limit)
    |> Enum.map(fn row ->
      visible_additions = Enum.take(row.additions, @contact_batch_addition_limit)

      %{
        row
        | additions: visible_additions,
          hidden_additions: max(length(row.additions) - length(visible_additions), 0)
      }
    end)
  end

  defp contact_networks_by_identity(identities) do
    Enum.reduce(list_or_empty(identities), %{}, fn
      %{"identity_id" => identity_id, "network" => network}, acc
      when is_integer(identity_id) and network in ["signal", "telegram", "whatsapp"] ->
        Map.put(acc, identity_id, contact_service(network))

      _invalid, acc ->
        acc
    end)
  end

  defp contact_batch_networks(card, networks_by_identity, additions) do
    networks =
      card["identity_ids"]
      |> list_or_empty()
      |> Enum.map(&Map.get(networks_by_identity, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    case networks do
      [] ->
        additions
        |> Enum.map(& &1.service)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> case do
          [] -> ["Messaging"]
          services -> services
        end

      networks ->
        networks
    end
  end

  defp contact_batch_review_counts(payload, rows) do
    to_update = count_or(payload["contact_count"], length(rows))
    contacts = max(contact_batch_total_contacts(payload), to_update)

    %{
      identities:
        count_or(payload["identity_count"], length(list_or_empty(payload["identities"]))),
      contacts: contacts,
      to_update: to_update,
      already_present: max(contacts - to_update, 0),
      additions:
        count_or(
          payload["addition_count"],
          Enum.sum(Enum.map(rows, &(length(&1.additions) + &1.hidden_additions)))
        )
    }
  end

  defp contact_batch_total_contacts(payload) do
    payload["identities"]
    |> list_or_empty()
    |> Enum.flat_map(fn
      %{"contact_uid" => contact_uid} when is_binary(contact_uid) and contact_uid != "" ->
        [contact_uid]

      _invalid ->
        []
    end)
    |> Enum.uniq()
    |> length()
  end

  defp contact_batch_completion(payload, outcome) when is_map(payload) and is_map(outcome) do
    rows = contact_batch_rows(payload)
    counts = contact_batch_review_counts(payload, rows)
    updated = outcome["updated_contact_count"]
    identities = outcome["identity_count"]
    additions = outcome["addition_count"]

    if nonnegative_integer?(updated) and nonnegative_integer?(identities) and
         nonnegative_integer?(additions) and updated == counts.to_update and
         identities == counts.identities and additions == counts.additions and
         counts.contacts >= updated do
      {:ok,
       %{
         updated: updated,
         contacts: counts.contacts,
         already_present: counts.contacts - updated,
         additions: additions,
         identities: identities
       }}
    else
      :error
    end
  end

  defp contact_batch_completion(_payload, _outcome), do: :error

  defp incomplete_contact_batch_message(:carddav_batch_possibly_partial) do
    "The CardDAV contact update may be partly applied. Review Contacts before retrying."
  end

  defp incomplete_contact_batch_message(:carddav_batch_outcome_uncertain) do
    "The CardDAV contact update has an uncertain outcome. Review Contacts before retrying."
  end

  defp incomplete_contact_batch_message(:drift) do
    "The CardDAV contact update was not applied because the reviewed contacts changed."
  end

  defp incomplete_contact_batch_message(_outcome) do
    "The CardDAV contact update finished without a complete confirmed result. Review Contacts before retrying."
  end

  defp count_or(count, _fallback) when is_integer(count) and count >= 0, do: count
  defp count_or(_count, fallback), do: fallback

  defp nonnegative_integer?(value), do: is_integer(value) and value >= 0

  defp list_or_empty(value) when is_list(value), do: value
  defp list_or_empty(_value), do: []

  defp additions_summary([], network), do: "#{network} contact point"

  defp additions_summary(additions, _network) do
    Enum.map_join(additions, ", ", &contact_addition_label/1)
  end

  defp contact_addition_label(addition) do
    if addition.service == "" do
      "#{addition.kind} · #{addition.value}"
    else
      "#{addition.kind} · #{addition.service} · #{addition.value}"
    end
  end

  defp contact_service(network) when is_binary(network) and network != "",
    do: network |> String.replace("_", " ") |> String.capitalize() |> display_text()

  defp contact_service(_network), do: "Messaging"

  defp email_resolution_operation("delivered"), do: "Record as delivered"
  defp email_resolution_operation("not_delivered"), do: "Record as not delivered"
  defp email_resolution_operation(_resolution), do: "Reconcile email delivery"

  defp quoted_subject(subject) when is_binary(subject), do: ~s("#{subject}")
  defp quoted_subject(_subject), do: "unknown message"

  defp display_recipients(recipients) when is_list(recipients), do: Enum.join(recipients, ", ")
  defp display_recipients(_recipients), do: "—"

  defp claimed_time(claimed_at) when is_integer(claimed_at),
    do: "#{claimed_at} unix seconds"

  defp claimed_time(_claimed_at), do: "—"

  defp email_resolution_authority_note("delivered") do
    "Records local positive delivery evidence and releases the unresolved claim. It does not send or resend the email."
  end

  defp email_resolution_authority_note("not_delivered") do
    "Records the owner's non-delivery classification and releases the unresolved claim. The original request remains non-retryable; this does not send or resend the email."
  end

  defp email_resolution_authority_note(_resolution) do
    "Classifies the unresolved local delivery claim only. It does not send or resend the email."
  end

  defp exact_detail_label("console.reconcile_email_send", :before),
    do: "uncertain-send snapshot"

  defp exact_detail_label("console.reconcile_email_send", :after),
    do: "manual classification"

  defp exact_detail_label("console.release_beeper_writer", :after),
    do: "reviewed writer state"

  defp exact_detail_label("console.reveal_secret", :after),
    do: "bound stored credential"

  defp exact_detail_label(_tool, :before), do: "before definition"
  defp exact_detail_label(_tool, :after), do: "after definition"

  defp setting_label(payload) do
    display_text(payload["label"] || setting_key(payload))
  end

  defp setting_key(payload) do
    [payload["context"], payload["key"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(".")
    |> case do
      "" -> "setting"
      key -> key
    end
  end

  defp setting_value(
         %{"context" => "email", "key" => "allowed_recipients"},
         []
       ),
       do: "Any recipient (unrestricted)"

  defp setting_value(
         %{"context" => "email", "key" => "allowed_recipients"},
         value
       )
       when is_list(value),
       do: value |> Enum.join(", ") |> display_text()

  defp setting_value(_payload, value) when is_binary(value), do: display_text(value)
  defp setting_value(_payload, value), do: value |> Jason.encode!() |> display_text()

  defp pretty_json(value), do: Jason.encode!(value, pretty: true)

  defp policy_word(1), do: "policy"
  defp policy_word(_count), do: "policies"

  defp identity_word(1), do: "identity"
  defp identity_word(_count), do: "identities"

  defp display_text(value) when is_binary(value) do
    Regex.replace(@unsafe_display_characters, value, fn character ->
      [codepoint] = String.to_charlist(character)

      hex =
        codepoint
        |> Integer.to_string(16)
        |> String.upcase()
        |> String.pad_leading(4, "0")

      "\\u{#{hex}}"
    end)
  end

  defp display_text(nil), do: ""
  defp display_text(value), do: value |> to_string() |> display_text()

  defp success_level("console.add_contact_messaging_endpoints", payload, outcome) do
    if match?({:ok, _counts}, contact_batch_completion(payload, outcome)),
      do: :info,
      else: :error
  end

  defp success_level(tool, _payload, outcome), do: success_level(tool, outcome)

  defp success_level("trigger.fire_now", %{"status" => status})
       when status in ["error", "failed"],
       do: :error

  defp success_level(_tool, _outcome), do: :info
end
