defmodule McpWeb.Console.EmailOperationsLive do
  @moduledoc """
  Owner-facing reconciliation for email sends whose SMTP outcome is uncertain.

  This is an operational Email surface, not an approval inbox. Exact Sent-folder
  evidence may resolve a claim directly. An owner decision stages the canonical
  `console.reconcile_email_send` effect and opens the shared row-bound passkey
  review; Approve later preserves that same row in the global Approvals inbox.
  """
  use McpWeb, :live_view

  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]
  import McpWeb.Console.Components

  alias Mcp.DataSources.Events
  alias McpWeb.Console.{ApprovalComponents, InlineApproval}

  @inline_approval_tools ~w(console.reconcile_email_send)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())
      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())
    end

    {:ok,
     socket
     |> assign(
       page_title: "Email delivery",
       owner: Mcp.Auth.Config.owner_username(),
       unknown_send_count: 0,
       unknown_send_visible_count: 0,
       unknown_send_checks: %{},
       unknown_send_checking: MapSet.new(),
       pending_email_resolutions: %{}
     )
     |> stream_configure(:unknown_sends, dom_id: &unknown_send_dom_id/1)
     |> stream(:unknown_sends, [])
     |> InlineApproval.init()
     |> load()}
  end

  defp load(socket) do
    unknown_sends = Mcp.Email.list_unknown_sends()
    unknown_send_count = Mcp.Email.unknown_send_count()
    pending_email_resolutions = pending_email_resolutions()

    socket
    |> assign(
      unknown_send_count: max(unknown_send_count, length(unknown_sends)),
      unknown_send_visible_count: length(unknown_sends),
      pending_email_resolutions: pending_email_resolutions
    )
    |> stream(:unknown_sends, unknown_sends, reset: true)
  end

  @impl true
  def handle_info({:inline_approval_ready, id}, socket),
    do: {:noreply, InlineApproval.ready(socket, id)}

  def handle_info({:inline_approval_timeout, id, nonce}, socket),
    do: {:noreply, InlineApproval.timeout(socket, id, nonce, @inline_approval_tools)}

  def handle_info({:data_source_updated, mcp, source_id}, socket)
      when is_binary(mcp) and is_binary(source_id) do
    if {mcp, source_id} == Events.email_delivery_identity(),
      do: {:noreply, load(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, load(socket)}

  def handle_info({:resolved, summary}, socket) do
    active_id = socket.assigns.inline_approval && socket.assigns.inline_approval.id

    socket =
      socket
      |> InlineApproval.resolved(summary)
      |> load()

    socket =
      if active_id && active_id == summary[:id] do
        put_flash(socket, :info, inline_resolution_message(summary[:status]))
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_async({:check_unknown_send, client_request_id}, {:ok, result}, socket) do
    {:noreply, finish_unknown_send_check(socket, client_request_id, result)}
  end

  def handle_async({:check_unknown_send, client_request_id}, {:exit, _reason}, socket) do
    {:noreply,
     finish_unknown_send_check(
       socket,
       client_request_id,
       {:error, :evidence_check_failed}
     )}
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event("check_unknown_send", %{"id" => client_request_id}, socket) do
    cond do
      MapSet.member?(socket.assigns.unknown_send_checking, client_request_id) ->
        {:noreply, socket}

      Map.has_key?(socket.assigns.pending_email_resolutions, client_request_id) ->
        reopen_pending_resolution(socket, client_request_id)

      true ->
        {:noreply,
         socket
         |> update(:unknown_send_checking, &MapSet.put(&1, client_request_id))
         |> update(:unknown_send_checks, &Map.delete(&1, client_request_id))
         |> load()
         |> start_async(
           {:check_unknown_send, client_request_id},
           fn -> Mcp.Email.check_unknown_send(client_request_id) end
         )}
    end
  end

  def handle_event("check_unknown_send", _params, socket),
    do: {:noreply, put_flash(socket, :error, "That email delivery claim is invalid.")}

  def handle_event(
        "prepare_unknown_send_resolution",
        %{"id" => client_request_id, "resolution" => resolution},
        socket
      )
      when resolution in ["delivered", "not_delivered"] do
    cond do
      MapSet.member?(socket.assigns.unknown_send_checking, client_request_id) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Wait for the Sent evidence check before recording this outcome."
         )}

      Map.has_key?(socket.assigns.pending_email_resolutions, client_request_id) ->
        reopen_pending_resolution(socket, client_request_id)

      true ->
        stage_unknown_send_resolution(socket, client_request_id, resolution)
    end
  end

  def handle_event("prepare_unknown_send_resolution", _params, socket),
    do: {:noreply, put_flash(socket, :error, "That email delivery classification is invalid.")}

  def handle_event("review_unknown_send_resolution", %{"id" => client_request_id}, socket),
    do: reopen_pending_resolution(socket, client_request_id)

  def handle_event("review_unknown_send_resolution", _params, socket),
    do: {:noreply, put_flash(socket, :error, "That email delivery decision is invalid.")}

  def handle_event("close_inline_approval", _params, socket),
    do: {:noreply, InlineApproval.close(socket)}

  def handle_event("discard_inline_approval", %{"id" => id}, socket) do
    case InlineApproval.discard(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, "Email delivery classification discarded.")}

      {:error, _reason, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "That email reconciliation request is no longer pending.")}
    end
  end

  def handle_event("inline_approval_begin", %{"id" => id}, socket) do
    case InlineApproval.begin(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, :review_required, socket} ->
        {:noreply, socket}

      {:error, :expired, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "That email reconciliation approval expired. Record the outcome again."
         )}

      {:error, reason, socket} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Email reconciliation approval could not start — #{InlineApproval.reason_text(reason)}."
         )}
    end
  end

  def handle_event("inline_approval_complete", params, socket) do
    case InlineApproval.complete(socket, params, @inline_approval_tools) do
      {:ok, socket, approval, outcome} ->
        {level, message} =
          ApprovalComponents.success_notice(approval.tool, approval.payload, outcome)

        {:noreply,
         socket
         |> load()
         |> put_flash(level, message)}

      {:retry, socket} ->
        {:noreply, socket}

      {:resolved_elsewhere, socket, status} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, inline_resolution_message(status))}

      {:terminal_error, socket, :drift} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "The uncertain-send claim changed since review. Nothing was classified."
         )}

      {:terminal_error, socket, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Email reconciliation approval failed — #{InlineApproval.reason_text(reason)}. Nothing was classified."
         )}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @inline_approval_tools)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:data_sources} path="~/data-sources/email" flash={@flash}>
      <.prompt path="~/data-sources/email" cmd="email delivery --needs-review" />

      <div class="mb-4 flex items-center justify-between flex-wrap gap-3">
        <.link navigate="/data-sources" class="tc-btn-link">← all data sources</.link>
        <button
          id="email-delivery-refresh"
          type="button"
          class="tc-btn tc-btn-ghost tc-btn-sm"
          phx-click="refresh"
        >
          ↻ refresh
        </button>
      </div>

      <.cmd_note>
        this is an operational exception queue · exact Sent evidence resolves directly; recording a
        manual outcome opens a passkey approval
      </.cmd_note>

      <section
        id="unknown-email-delivery"
        aria-labelledby="unknown-email-delivery-title"
        tabindex="-1"
      >
        <.section_title>
          <span id="unknown-email-delivery-title">email delivery exceptions</span>
          <span class="dim">
            // {@unknown_send_count} {pluralize(@unknown_send_count, "message")}
          </span>
        </.section_title>

        <p id="unknown-email-delivery-guidance" class="tc-note mb-4">
          Check Sent first for an exact Message-ID match. A match resolves the exception
          automatically. No match leaves delivery unknown—it does not prove non-delivery. If you
          have other evidence, record the outcome through a fresh passkey review. Nothing on this
          page sends or resends email.
        </p>

        <div
          :if={@unknown_send_count == 0}
          id="unknown-email-delivery-empty"
          class="tc-card tc-card-pad"
        >
          <p class="tc-empty">
            ∅ no email delivery outcomes need review — <span class="green">queue clean</span>
          </p>
        </div>

        <p
          :if={@unknown_send_count > @unknown_send_visible_count}
          id="unknown-email-delivery-truncated"
          class="tc-note mb-3"
          role="status"
        >
          Showing the newest {@unknown_send_visible_count} of {@unknown_send_count} messages.
          Resolve shown exceptions to reveal older ones.
        </p>

        <div
          id="unknown-email-delivery-list"
          class="flex flex-col gap-[11px]"
          phx-update="stream"
          aria-describedby="unknown-email-delivery-guidance"
        >
          <.unknown_send_card
            :for={{dom_id, claim} <- @streams.unknown_sends}
            id={dom_id}
            claim={claim}
            check={Map.get(@unknown_send_checks, claim.client_request_id)}
            checking?={MapSet.member?(@unknown_send_checking, claim.client_request_id)}
            pending_resolution={Map.get(@pending_email_resolutions, claim.client_request_id)}
          />
        </div>
      </section>

      <.inline_approval_dialog
        :if={@inline_approval}
        approval={@inline_approval}
        ready?={@inline_approval_ready?}
        busy?={@inline_approval_busy?}
        error={@inline_approval_error}
        return_focus={@inline_approval_return_focus}
        fallback_focus={@inline_approval_fallback_focus}
        review_request_id={"inline-#{@inline_approval.id}"}
      />
    </.console_layout>
    """
  end

  attr :id, :string, required: true
  attr :claim, :map, required: true
  attr :check, :atom, default: nil
  attr :checking?, :boolean, default: false
  attr :pending_resolution, :map, default: nil

  defp unknown_send_card(assigns) do
    assigns = assign(assigns, :dom_key, unknown_send_dom_key(assigns.claim.client_request_id))

    ~H"""
    <article
      id={@id}
      class="tc-card-pending"
      aria-labelledby={"unknown-send-title-#{@dom_key}"}
      data-client-request-id={@claim.client_request_id}
    >
      <div class="flex items-start justify-between flex-wrap gap-5">
        <div class="min-w-0" style="flex:1 1 32rem">
          <div class="tc-row-head">RESULT UNKNOWN</div>
          <h3
            id={"unknown-send-title-#{@dom_key}"}
            class="text-[14px] font-bold mt-1"
            style="overflow-wrap:anywhere"
          >
            <bdi dir="auto">{safe_subject(@claim.subject)}</bdi>
          </h3>

          <dl class="grid grid-cols-1 sm:grid-cols-2 gap-[8px] mt-3 text-[11.5px]">
            <div>
              <dt class="faint">recipients</dt>
              <dd style="color:var(--ink-2);overflow-wrap:anywhere">
                <bdi dir="auto">{safe_recipients(@claim.recipients)}</bdi>
              </dd>
            </div>
            <div>
              <dt class="faint">attempted</dt>
              <dd class="mono" style="color:var(--ink-2)">
                {format_claimed_at(@claim.claimed_at)}
              </dd>
            </div>
            <div class="sm:col-span-2">
              <dt class="faint">Message-ID</dt>
              <dd class="mono" style="color:var(--ink-2);overflow-wrap:anywhere">
                <bdi dir="ltr">{ApprovalComponents.safe_display_text(@claim.message_id)}</bdi>
              </dd>
            </div>
          </dl>

          <p
            :if={@checking?}
            id={"unknown-send-status-#{@dom_key}"}
            class="tc-note mt-3"
            role="status"
          >
            Checking the configured Sent folder for an exact Message-ID match…
          </p>
          <p
            :if={@check == :unproven}
            id={"unknown-send-status-#{@dom_key}"}
            class="tc-note mt-3"
            role="status"
          >
            No exact Sent match. Delivery remains unknown; this is not evidence of
            non-delivery.
          </p>
          <p
            :if={@check == :sent_mailbox_not_configured}
            id={"unknown-send-status-#{@dom_key}"}
            class="tc-scope-review-error mt-3"
            role="alert"
          >
            Sent folder not configured. Configure the exact Sent folder in <.link
              navigate="/settings#set-email-sent_mailbox"
              class="tc-btn-link"
            >Console Settings</.link>. The exception
            remains unresolved.
          </p>
          <p
            :if={@check == :unavailable}
            id={"unknown-send-status-#{@dom_key}"}
            class="tc-scope-review-error mt-3"
            role="alert"
          >
            Sent evidence is unavailable. The exception remains unresolved.
          </p>
        </div>

        <div class="flex flex-col gap-3" style="flex:0 1 19rem">
          <div :if={@pending_resolution}>
            <div class="tc-row-head mb-2">DECISION PENDING</div>
            <p
              id={"unknown-send-pending-#{@dom_key}"}
              class="tc-note mb-3"
              role="status"
            >
              {pending_resolution_label(@pending_resolution.resolution)} outcome awaiting approval.
              Nothing has changed yet. Review and discard this decision to check Sent or choose
              another outcome.
            </p>
            <button
              id={"unknown-send-review-#{@dom_key}"}
              type="button"
              class="tc-btn tc-btn-sm tc-btn-primary"
              phx-click="review_unknown_send_resolution"
              phx-value-id={@claim.client_request_id}
            >
              review decision
            </button>
          </div>

          <div :if={is_nil(@pending_resolution)}>
            <div class="tc-row-head mb-2">RECOMMENDED</div>
            <button
              id={"unknown-send-check-#{@dom_key}"}
              type="button"
              class="tc-btn tc-btn-sm tc-btn-primary"
              phx-click="check_unknown_send"
              phx-value-id={@claim.client_request_id}
              phx-disable-with="checking Sent…"
              disabled={@checking?}
            >
              check Sent
            </button>
          </div>

          <div :if={is_nil(@pending_resolution)}>
            <div class="tc-row-head mb-2">OTHER EVIDENCE</div>
            <div
              class="flex flex-wrap gap-[9px]"
              aria-label="Record email delivery outcome"
            >
              <button
                id={"unknown-send-delivered-#{@dom_key}"}
                type="button"
                class="tc-btn tc-btn-sm tc-btn-ghost"
                phx-click="prepare_unknown_send_resolution"
                phx-value-id={@claim.client_request_id}
                phx-value-resolution="delivered"
                disabled={@checking?}
              >
                record delivered
              </button>
              <button
                id={"unknown-send-not-delivered-#{@dom_key}"}
                type="button"
                class="tc-btn tc-btn-sm tc-btn-ghost"
                phx-click="prepare_unknown_send_resolution"
                phx-value-id={@claim.client_request_id}
                phx-value-resolution="not_delivered"
                disabled={@checking?}
              >
                record not delivered
              </button>
            </div>
          </div>
        </div>
      </div>
    </article>
    """
  end

  defp finish_unknown_send_check(socket, client_request_id, result) do
    socket =
      update(
        socket,
        :unknown_send_checking,
        &MapSet.delete(&1, client_request_id)
      )

    case result do
      {:ok, :resolved} ->
        socket
        |> update(:unknown_send_checks, &Map.delete(&1, client_request_id))
        |> load()
        |> put_flash(:info, "Exact Sent-mailbox evidence found; the send was reconciled.")

      {:ok, :not_found} ->
        socket
        |> update(
          :unknown_send_checks,
          &Map.put(&1, client_request_id, :unproven)
        )
        |> load()

      {:error, :sent_mailbox_not_configured} ->
        socket
        |> update(
          :unknown_send_checks,
          &Map.put(&1, client_request_id, :sent_mailbox_not_configured)
        )
        |> load()

      _other ->
        socket
        |> update(
          :unknown_send_checks,
          &Map.put(&1, client_request_id, :unavailable)
        )
        |> load()
    end
  end

  defp stage_unknown_send_resolution(socket, client_request_id, resolution) do
    with {:ok, effect} <-
           Mcp.Email.prepare_unknown_send_resolution(
             client_request_id,
             resolution,
             socket.assigns.owner
           ),
         {:ok, socket, _row, disposition} <-
           InlineApproval.stage(
             socket,
             "console.reconcile_email_send",
             effect,
             @inline_approval_tools,
             open?: true,
             dedupe_fields: ["client_request_id"],
             return_focus: unknown_send_review_selector(client_request_id),
             fallback_focus: "#unknown-email-delivery"
           ) do
      message =
        case disposition do
          :staged -> "Email delivery classification staged. Nothing has changed yet."
          :existing -> "Existing email delivery classification reopened. Nothing has changed."
        end

      {:noreply,
       socket
       |> load()
       |> put_flash(:info, message)}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Email delivery classification could not be staged — #{InlineApproval.reason_text(reason)}."
         )}
    end
  end

  defp reopen_pending_resolution(socket, client_request_id) do
    with %{id: id} <-
           Map.get(socket.assigns.pending_email_resolutions, client_request_id),
         %{
           status: "pending",
           tool: "console.reconcile_email_send",
           origin_connection_id: "console"
         } = row <- Mcp.Approvals.get(id) do
      {:noreply,
       socket
       |> InlineApproval.open(row, @inline_approval_tools,
         return_focus: unknown_send_review_selector(client_request_id),
         fallback_focus: "#unknown-email-delivery"
       )
       |> put_flash(:info, "Reviewing the existing email delivery decision. Nothing has changed.")}
    else
      _other ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "That email delivery decision is no longer pending.")}
    end
  end

  defp pending_email_resolutions do
    @inline_approval_tools
    |> Mcp.Approvals.list_pending_with_payload()
    |> Enum.reduce(%{}, fn
      %{
        id: id,
        origin_connection_id: "console",
        payload: %{"client_request_id" => client_request_id, "resolution" => resolution}
      },
      acc
      when is_binary(client_request_id) and
             resolution in ["delivered", "not_delivered"] ->
        Map.put_new(acc, client_request_id, %{id: id, resolution: resolution})

      _approval, acc ->
        acc
    end)
  end

  defp unknown_send_dom_id(%{client_request_id: client_request_id}),
    do: "unknown-send-#{unknown_send_dom_key(client_request_id)}"

  defp unknown_send_dom_key(client_request_id) when is_binary(client_request_id) do
    :crypto.hash(:sha256, client_request_id)
    |> Base.url_encode64(padding: false)
  end

  defp unknown_send_review_selector(client_request_id),
    do: "#unknown-send-review-#{unknown_send_dom_key(client_request_id)}"

  defp pending_resolution_label("delivered"), do: "Delivered"
  defp pending_resolution_label("not_delivered"), do: "Not delivered"

  defp safe_recipients(recipients) when is_list(recipients) do
    case Enum.join(recipients, ", ") do
      "" -> "—"
      joined -> ApprovalComponents.safe_display_text(joined)
    end
  end

  defp safe_recipients(_recipients), do: "—"

  defp safe_subject(subject) when is_binary(subject) and subject != "",
    do: ApprovalComponents.safe_display_text(subject)

  defp safe_subject(_subject), do: "(no subject)"

  defp format_claimed_at(claimed_at) when is_integer(claimed_at) do
    case DateTime.from_unix(claimed_at) do
      {:ok, claimed_at_datetime} ->
        "#{DateTime.to_iso8601(claimed_at_datetime)} · #{rel_time(claimed_at)}"

      {:error, _reason} ->
        rel_time(claimed_at)
    end
  end

  defp format_claimed_at(_claimed_at), do: "—"

  defp inline_resolution_message("executed"),
    do: "Email delivery classification was completed in another Console tab."

  defp inline_resolution_message("denied"),
    do: "Email delivery classification was discarded in another Console tab."

  defp inline_resolution_message(_status),
    do: "Email delivery classification is no longer pending."
end
