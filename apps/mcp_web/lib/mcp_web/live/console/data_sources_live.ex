defmodule McpWeb.Console.DataSourcesLive do
  @moduledoc """
  Data Sources (§ provider connections and scheduled remote flows). Shows every
  fixed service that periodically fetches from or sends to a remote provider,
  with capability-specific state and actions. OAuth connections open authorization
  on the public MCP host; credential-backed sources link to their management
  surface. Driven by `Mcp.DataSources`.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components
  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]

  alias Mcp.DataSources.Events
  alias McpWeb.Console.{ApprovalComponents, InlineApproval}

  @journal_upload_max_bytes 10 * 1024 * 1024
  @journal_modal_copy "Choose the Journal Entries CSV from a WHOOP export. Workouts, sleep, cycles, and recovery continue to come from the API. Overlapping exports are safe, and a missing row never deletes stored data."
  @event_reload_debounce_ms 100
  @pending_refresh_ms 2_000
  @pending_refresh_limit 30
  @inline_approval_tools ~w(console.release_beeper_writer)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())
      Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())
    end

    {:ok,
     socket
     |> assign(
       page_title: "Data Sources",
       owner: Mcp.Auth.Config.owner_username(),
       journal_modal_copy: @journal_modal_copy,
       journal_modal?: false,
       journal_busy?: false,
       journal_result: nil,
       journal_error: nil,
       failure_modal: nil,
       event_reload_ref: nil,
       event_reload_sources: MapSet.new(),
       pending_refresh_ref: nil,
       pending_refresh_attempts: 0
     )
     |> InlineApproval.init()
     |> allow_upload(:whoop_journal,
       accept: ~w(.csv),
       max_entries: 1,
       max_file_size: @journal_upload_max_bytes,
       auto_upload: true,
       progress: &handle_progress/3
     )
     |> load()}
  end

  @impl true
  def handle_info({:inline_approval_ready, id}, socket),
    do: {:noreply, InlineApproval.ready(socket, id)}

  def handle_info({:inline_approval_timeout, id, nonce}, socket),
    do: {:noreply, InlineApproval.timeout(socket, id, nonce, @inline_approval_tools)}

  def handle_info({:resolved, summary}, socket) do
    active_id = socket.assigns.inline_approval && socket.assigns.inline_approval.id

    socket =
      socket
      |> InlineApproval.resolved(summary)
      |> load()

    socket =
      if active_id && active_id == summary[:id] do
        put_flash(socket, :info, writer_approval_resolution_message(summary[:status]))
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, socket}

  def handle_info({:data_source_updated, mcp, source_id}, socket)
      when is_binary(mcp) and is_binary(source_id) do
    source = {mcp, source_id}

    if source == Events.email_delivery_identity() or
         find_source(socket.assigns.groups, mcp, source_id) do
      {:noreply, schedule_event_reload(socket, source)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:data_source_updated, _mcp, _source_id}, socket), do: {:noreply, socket}

  def handle_info(:reload_data_sources, %{assigns: %{event_reload_ref: nil}} = socket),
    do: {:noreply, socket}

  def handle_info(:reload_data_sources, socket) do
    socket =
      assign(socket,
        event_reload_ref: nil,
        event_reload_sources: MapSet.new()
      )

    {:noreply, load(socket)}
  end

  def handle_info(:refresh_pending_data_sources, socket) do
    socket =
      assign(socket,
        pending_refresh_ref: nil,
        pending_refresh_attempts: socket.assigns.pending_refresh_attempts + 1
      )

    {:noreply, load(socket)}
  end

  defp load(socket) do
    groups = Mcp.DataSources.groups()

    socket
    |> assign(
      groups: groups,
      public_host: public_host(),
      unknown_send_count: Mcp.Email.unknown_send_count()
    )
    |> reconcile_pending_refresh(groups)
  end

  defp reconcile_pending_refresh(socket, groups) do
    pending? =
      Enum.any?(groups, fn group ->
        Enum.any?(group.sources, &Map.get(&1, :sync_pending, false))
      end)

    cond do
      not connected?(socket) ->
        socket

      pending? and is_nil(socket.assigns.pending_refresh_ref) and
          socket.assigns.pending_refresh_attempts < @pending_refresh_limit ->
        ref = Process.send_after(self(), :refresh_pending_data_sources, @pending_refresh_ms)
        assign(socket, :pending_refresh_ref, ref)

      not pending? ->
        cancel_pending_refresh(socket)

      true ->
        socket
    end
  end

  defp cancel_pending_refresh(socket) do
    if ref = socket.assigns.pending_refresh_ref, do: Process.cancel_timer(ref)
    assign(socket, pending_refresh_ref: nil, pending_refresh_attempts: 0)
  end

  # The configured public host (for the explanatory blurb) — derived from
  # PUBLIC_URL/:public_url, never hardcoded.
  defp public_host do
    case Application.get_env(:mcp, :public_url) do
      url when is_binary(url) and url != "" -> URI.parse(url).host || "the public MCP host"
      _ -> "the public MCP host"
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> cancel_event_reload() |> load()}
  end

  def handle_event("release_beeper_writer", _params, socket) do
    case current_beeper_writer_lease(socket.assigns.groups) do
      %{} = lease ->
        if releaseable_writer_lease?(lease) do
          effect = %{
            "expected_revision" => lease["revision"],
            "reviewed_writer_epoch" => lease["epoch"],
            "created_by" => "console:#{socket.assigns.owner}"
          }

          {:ok, socket, _row, disposition} =
            InlineApproval.stage(
              socket,
              "console.release_beeper_writer",
              effect,
              @inline_approval_tools,
              open?: true,
              return_focus: "#data-source-crm-chat-activity-release-writer",
              fallback_focus: "#data-sources-refresh"
            )

          message =
            case disposition do
              :staged -> "Writer release staged. Nothing has changed yet."
              :existing -> "Existing writer release reopened. Nothing has changed."
            end

          {:noreply, put_flash(socket, :info, message)}
        else
          {:noreply,
           socket
           |> load()
           |> put_flash(:error, "That writer lease is no longer held.")}
        end

      nil ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "Writer ownership is not available.")}
    end
  end

  def handle_event("close_inline_approval", _params, socket),
    do: {:noreply, InlineApproval.close(socket)}

  def handle_event("discard_inline_approval", %{"id" => id}, socket) do
    case InlineApproval.discard(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, "Writer release discarded. The current lease was not changed.")}

      {:error, _reason, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "That writer release is no longer pending.")}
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
         |> put_flash(:error, "That writer release expired. Review the current lease again.")}

      {:error, reason, socket} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Writer release approval could not start — #{InlineApproval.reason_text(reason)}."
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
         |> put_flash(:info, writer_approval_resolution_message(status))}

      {:terminal_error, socket, reason}
      when reason in [:drift, "writer_lease_conflict"] ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Writer ownership changed since review. Nothing was released; review the current lease again."
         )}

      {:terminal_error, socket, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Writer release failed — #{InlineApproval.reason_text(reason)}. Nothing was released."
         )}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @inline_approval_tools)}
  end

  def handle_event("disconnect", %{"mcp" => mcp, "id" => id}, socket) do
    case Mcp.DataSources.disconnect(mcp, id) do
      :ok ->
        Mcp.Approvals.console_audit(
          Mcp.Auth.Config.owner_username(),
          "datasource_disconnect",
          "#{mcp}/#{id}"
        )

        {:noreply, socket |> put_flash(:info, "Disconnected #{id}.") |> load()}

      :error ->
        {:noreply, put_flash(socket, :error, "Could not disconnect that source.")}
    end
  end

  def handle_event("open_whoop_journal_import", _params, socket) do
    {:noreply,
     assign(socket,
       journal_modal?: true,
       journal_busy?: false,
       journal_result: nil,
       journal_error: nil,
       failure_modal: nil
     )}
  end

  def handle_event("close_whoop_journal_import", _params, socket) do
    if socket.assigns.journal_busy? do
      {:noreply, socket}
    else
      {:noreply, assign(socket, journal_modal?: false, journal_result: nil, journal_error: nil)}
    end
  end

  def handle_event("noop", _params, socket), do: {:noreply, socket}

  def handle_event("open_sync_failures", %{"mcp" => mcp, "id" => id}, socket) do
    case find_source(socket.assigns.groups, mcp, id) do
      nil ->
        {:noreply, socket}

      source ->
        failures = Mcp.SyncFailures.recent(mcp, id, limit: 20)

        {:noreply,
         assign(socket,
           failure_modal: %{source: source, failures: failures},
           journal_modal?: false
         )}
    end
  end

  def handle_event("close_sync_failures", _params, socket) do
    {:noreply, assign(socket, failure_modal: nil)}
  end

  def handle_event("cancel_whoop_journal_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :whoop_journal, ref)}
  end

  # Provider writes can broadcast more than once for one transition (for
  # example, once for the sync ledger and once for retained diagnostics).
  # Keep the first timer fixed so a continuous stream cannot postpone the
  # authoritative reload indefinitely. A stable source identity enters the
  # batch once; malformed or unregistered identities never spend the fallback
  # polling budget.
  defp schedule_event_reload(socket, source) do
    if MapSet.member?(socket.assigns.event_reload_sources, source) do
      socket
    else
      socket
      |> assign(:pending_refresh_attempts, 0)
      |> update(:event_reload_sources, &MapSet.put(&1, source))
      |> ensure_event_reload()
    end
  end

  defp ensure_event_reload(%{assigns: %{event_reload_ref: ref}} = socket)
       when not is_nil(ref),
       do: socket

  defp ensure_event_reload(socket) do
    ref =
      case event_reload_debounce_ms() do
        0 ->
          send(self(), :reload_data_sources)
          :queued

        ms ->
          Process.send_after(self(), :reload_data_sources, ms)
      end

    assign(socket, :event_reload_ref, ref)
  end

  defp cancel_event_reload(socket) do
    if is_reference(socket.assigns.event_reload_ref),
      do: Process.cancel_timer(socket.assigns.event_reload_ref)

    assign(socket,
      event_reload_ref: nil,
      event_reload_sources: MapSet.new()
    )
  end

  defp event_reload_debounce_ms do
    Application.get_env(
      :mcp_web,
      :data_sources_reload_debounce_ms,
      @event_reload_debounce_ms
    )
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp handle_progress(:whoop_journal, entry, socket) do
    socket = assign(socket, journal_modal?: true, journal_busy?: !entry.done?)

    if entry.done? do
      result =
        consume_uploaded_entry(socket, entry, fn %{path: path} ->
          {:ok, Mcp.Health.Whoop.JournalImport.import_file(path, filename: entry.client_name)}
        end)

      {:noreply, record_journal_import(socket, entry, result)}
    else
      {:noreply, socket}
    end
  end

  defp record_journal_import(socket, entry, {:ok, {:ok, result}}),
    do: record_journal_import(socket, entry, {:ok, result})

  defp record_journal_import(socket, _entry, {:ok, {:error, reason}}),
    do: record_journal_import(socket, nil, {:error, reason})

  defp record_journal_import(socket, _entry, {:ok, result}) do
    Mcp.Approvals.console_audit(
      socket.assigns.owner,
      "whoop_journal_import",
      audit_journal_result(result)
    )

    socket
    |> assign(journal_busy?: false, journal_result: normalize_journal_result(result))
    |> assign(journal_error: nil)
    |> load()
  end

  defp record_journal_import(socket, _entry, {:error, reason}) do
    assign(socket,
      journal_busy?: false,
      journal_result: nil,
      journal_error: journal_error(reason)
    )
  end

  defp record_journal_import(socket, entry, {:postpone, _}) do
    assign(socket,
      journal_busy?: true,
      journal_result: nil,
      journal_error: "Still receiving #{entry.client_name}."
    )
  end

  # ── status badge ────────────────────────────────────────────────────────────────

  # A source's connection-state badge on the shared pill vocabulary (§ status
  # pills): connected→ok, degraded (expired token / sync errored)→idle,
  # absent (not configured / not connected)→off. Keeps this page on the same
  # tc-pill-* scale as tasks/triggers/documents rather than its own dot-text.
  defp badge(%{source_type: :scheduled_sync, configured: false}),
    do: %{label: "not configured", pill: "tc-pill-off"}

  defp badge(%{source_type: :scheduled_sync, enabled: false}),
    do: %{label: "disabled", pill: "tc-pill-off"}

  defp badge(%{source_type: :scheduled_sync, last_outcome: :partial}),
    do: %{label: "partial", pill: "tc-pill-idle"}

  defp badge(%{source_type: :scheduled_sync, last_outcome: :failed}),
    do: %{label: "needs attention", pill: "tc-pill-err"}

  defp badge(%{source_type: :scheduled_sync, last_error: error})
       when is_binary(error) and error != "",
       do: %{label: "needs attention", pill: "tc-pill-err"}

  defp badge(%{
         source_type: :scheduled_sync,
         sync: %{backfill: %{status: "running", complete: false}}
       }),
       do: %{label: "history in progress", pill: "tc-pill-idle"}

  defp badge(%{source_type: :scheduled_sync}),
    do: %{label: "scheduled", pill: "tc-pill-ok"}

  defp badge(%{source_type: :push_intake, configured: false}),
    do: %{label: "not configured", pill: "tc-pill-off"}

  defp badge(%{source_type: :push_intake, last_outcome: :failed}),
    do: %{label: "needs attention", pill: "tc-pill-err"}

  defp badge(%{source_type: :push_intake, last_error: error})
       when is_binary(error) and error != "",
       do: %{label: "needs attention", pill: "tc-pill-err"}

  defp badge(%{source_type: :push_intake, last_success_at: nil}),
    do: %{label: "awaiting first upload", pill: "tc-pill-idle"}

  defp badge(%{source_type: :push_intake}),
    do: %{label: "uploads received", pill: "tc-pill-ok"}

  defp badge(%{configured: false}), do: %{label: "not configured", pill: "tc-pill-off"}
  defp badge(%{connected: false}), do: %{label: "not connected", pill: "tc-pill-off"}

  defp badge(%{source_type: :oauth, connected: true, sync_enabled: false}),
    do: %{label: "connected · sync disabled", pill: "tc-pill-idle"}

  defp badge(%{source_type: :oauth, connected: true, sync_pending: true}),
    do: %{label: "connected · awaiting sync", pill: "tc-pill-idle"}

  defp badge(%{token_expired: true}), do: %{label: "token expired", pill: "tc-pill-idle"}

  defp badge(%{last_outcome: :partial}),
    do: %{label: "connected · last sync partial", pill: "tc-pill-idle"}

  defp badge(%{last_outcome: :failed}),
    do: %{label: "connected · last sync errored", pill: "tc-pill-idle"}

  defp badge(%{
         source_type: :oauth,
         connected: true,
         status_tracked: false,
         last_error: error
       })
       when is_binary(error) and error != "",
       do: %{label: "connected · refresh errored", pill: "tc-pill-idle"}

  defp badge(%{last_error: e}) when is_binary(e) and e != "",
    do: %{label: "connected · last sync errored", pill: "tc-pill-idle"}

  defp badge(_), do: %{label: "connected", pill: "tc-pill-ok"}

  defp source_state_class(src) do
    case badge(src).pill do
      "tc-pill-ok" -> "tc-source-ok"
      "tc-pill-idle" -> "tc-source-idle"
      "tc-pill-err" -> "tc-source-error"
      _ -> "tc-source-off"
    end
  end

  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :value_class, :string, default: nil

  slot :inner_block, required: true

  defp source_fact(assigns) do
    ~H"""
    <div id={@id} class="tc-source-fact">
      <dt>{@label}</dt>
      <dd class={@value_class}>{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:data_sources} path="~/data-sources" flash={@flash}>
      <.prompt path="~/data-sources" cmd="datasources status" />

      <div class="tc-card tc-card-pad mb-6 text-sm flex items-start justify-between gap-4">
        <p class="text-[12.5px] leading-[1.65]" style="color:var(--ink-2)">
          # remote services and authenticated push intakes the umbrella reads from or writes to. oauth sources connect on <span class="mono break-words">{@public_host}</span>; credential-backed sources link to their management surface.
          every source states its cadence and data-flow direction; untracked outcomes are named explicitly.
        </p>
        <button
          id="data-sources-refresh"
          class="tc-btn tc-btn-ghost shrink-0"
          phx-click="refresh"
        >
          ↻ refresh
        </button>
      </div>

      <aside
        :if={@unknown_send_count > 0}
        id="email-delivery-attention"
        class="tc-card-pending mb-6"
        aria-labelledby="email-delivery-attention-title"
      >
        <div class="flex items-center justify-between flex-wrap gap-4">
          <div style="flex:1 1 32rem">
            <div class="tc-row-head">NEEDS REVIEW</div>
            <h2 id="email-delivery-attention-title" class="text-[14px] font-bold mt-1">
              Email delivery needs review
            </h2>
            <p class="tc-note mt-2">
              {count_line(
                @unknown_send_count,
                "send attempt"
              )} ended without a definite result. A message may already have been accepted.
              Review Sent evidence before recording an outcome; nothing will be resent.
            </p>
          </div>
          <.link
            id="email-delivery-attention-review"
            navigate="/data-sources/email"
            class="tc-btn tc-btn-primary tc-btn-sm"
          >
            review {count_line(@unknown_send_count, "message")}
          </.link>
        </div>
      </aside>

      <section
        :for={group <- @groups}
        id={"data-source-group-#{group.id}"}
        class="mb-9"
        aria-label={group.title}
      >
        <.section_title>{group.title}</.section_title>
        <p class="tc-note"># {group.blurb}</p>

        <div class="tc-source-list">
          <article
            :for={src <- group.sources}
            id={"data-source-#{src.mcp}-#{src.id}"}
            class={["tc-card", "tc-source-card", source_state_class(src)]}
          >
            <div class="tc-source-overview">
              <div class="tc-source-heading">
                <h3 class="tc-source-name">{src.name}</h3>
                <span
                  id={"data-source-#{src.mcp}-#{src.id}-status"}
                  class={["tc-pill", badge(src).pill]}
                  role="status"
                  aria-live="polite"
                  aria-atomic="true"
                >
                  {badge(src).label}
                </span>
              </div>

              <p class="tc-source-description">{src.blurb}</p>
            </div>

            <dl class="tc-source-facts">
              <.source_fact
                id={"data-source-#{src.mcp}-#{src.id}-schedule"}
                label="schedule"
              >
                {src.schedule}
              </.source_fact>
              <.source_fact
                id={"data-source-#{src.mcp}-#{src.id}-flow"}
                label="flow"
              >
                {flow_line(src.direction)}
              </.source_fact>
              <.source_fact
                :if={src.source_type == :oauth and src.connected}
                id={"data-source-#{src.mcp}-#{src.id}-credential"}
                label="credential"
              >
                token {token_line(src)}
              </.source_fact>
              <.source_fact
                :if={
                  src.source_type == :oauth and src.connected and
                    Map.get(src, :scope) not in [nil, ""]
                }
                id={"data-source-#{src.mcp}-#{src.id}-scope"}
                label="provider scope"
              >
                {src.scope}
              </.source_fact>
              <.source_fact
                :if={src.source_type == :oauth and src.connected}
                id={"data-source-#{src.mcp}-#{src.id}-recent"}
                label={Map.get(src, :status_label, "last sync")}
              >
                {sync_line(src)}
              </.source_fact>
              <.source_fact
                :if={src.source_type == :scheduled_sync and account?(src)}
                id={"data-source-#{src.mcp}-#{src.id}-account"}
                label="account"
              >
                {account_line(src)}
              </.source_fact>
              <.source_fact
                :if={src.source_type == :scheduled_sync}
                id={"data-source-#{src.mcp}-#{src.id}-recent"}
                label="recent sync"
              >
                {recent_sync_line(src)}
              </.source_fact>
              <.source_fact
                :if={src.source_type == :push_intake}
                id={"data-source-#{src.mcp}-#{src.id}-recent"}
                label="recent upload"
              >
                {recent_sync_line(src)}
              </.source_fact>
              <.source_fact
                :if={beeper_writer_lease(src)}
                id="data-source-crm-chat-activity-writer-fencing"
                label="writer fencing"
              >
                {beeper_writer_fencing_line(src)}
              </.source_fact>
              <.source_fact
                :if={beeper_writer_lease(src)}
                id="data-source-crm-chat-activity-current-holder"
                label="current holder"
              >
                {beeper_current_writer_line(src)}
              </.source_fact>
              <.source_fact
                :if={beeper_writer_lease(src)}
                id="data-source-crm-chat-activity-writer-lease"
                label="writer lease"
              >
                {beeper_writer_lease_line(src)}
              </.source_fact>
              <.source_fact
                :if={src.source_type == :scheduled_sync and history?(src)}
                id={"data-source-#{src.mcp}-#{src.id}-history"}
                label="history"
              >
                {history_line(src)}
              </.source_fact>
              <.source_fact
                :for={detail <- details(src)}
                id={Map.get(detail, :id)}
                label={detail.label}
              >
                {detail.value}
              </.source_fact>
              <.source_fact
                :if={src.last_error not in [nil, ""]}
                id={"data-source-#{src.mcp}-#{src.id}-error"}
                label="error"
                value_class="red"
              >
                {String.slice(src.last_error || "", 0, 80)}
              </.source_fact>
            </dl>

            <div
              id={"data-source-#{src.mcp}-#{src.id}-actions"}
              class="tc-source-actions"
            >
              <.link
                :if={src.source_type in [:scheduled_sync, :push_intake]}
                id={"data-source-#{src.mcp}-#{src.id}-settings"}
                navigate={src.manage_url}
                class={[
                  "tc-btn tc-btn-sm",
                  if(src.configured, do: "tc-btn-ghost", else: "tc-btn-primary")
                ]}
              >
                {manage_label(src)}
              </.link>
              <a
                :if={oauth_connect_action?(src)}
                id={"data-source-#{src.mcp}-#{src.id}-connect"}
                href={src.manage_url}
                target="_blank"
                rel="noopener noreferrer"
                class={[
                  "tc-btn tc-btn-sm",
                  if(connect_action_primary?(src), do: "tc-btn-primary", else: "tc-btn-ghost")
                ]}
              >
                {connect_label(src)}
              </a>
              <button
                :if={whoop_source?(src)}
                id="data-source-health-whoop-import-journal"
                type="button"
                class="tc-btn tc-btn-ghost tc-btn-sm"
                phx-click="open_whoop_journal_import"
              >
                import journal CSV
              </button>
              <button
                :if={failure_count(src) > 0}
                id={"data-source-#{src.mcp}-#{src.id}-failures"}
                type="button"
                class="tc-btn tc-btn-ghost tc-btn-sm"
                phx-click="open_sync_failures"
                phx-value-mcp={src.mcp}
                phx-value-id={src.id}
              >
                view recent failures ({failure_count(src)})
              </button>
              <button
                :if={releaseable_beeper_writer?(src)}
                id="data-source-crm-chat-activity-release-writer"
                type="button"
                class="tc-btn tc-btn-sm tc-btn-danger"
                phx-click="release_beeper_writer"
              >
                release writer lease
              </button>
              <span
                :if={beeper_writer_lease(src)}
                id="data-source-crm-chat-activity-writer-note"
                class="tc-source-action-note"
              >
                {beeper_writer_note(src)}
              </span>
              <span
                :if={src.source_type == :oauth and !src.configured}
                class="tc-source-action-note"
              >
                set {String.upcase(src.id)}_CLIENT_ID/SECRET on the server
              </span>
              <span
                :if={src.source_type == :oauth and src.connected and Map.get(src, :sync_pending)}
                class="tc-source-action-note"
              >
                authorization updated · awaiting a fresh sync
              </span>
              <span
                :if={
                  src.source_type == :oauth and src.connected and
                    Map.get(src, :sync_enabled) == false
                }
                class="tc-source-action-note"
              >
                automatic sync is disabled on this server
              </span>
              <button
                :if={src.source_type == :oauth and src.connected}
                class="tc-btn-link tc-btn-link-danger tc-source-disconnect"
                phx-click="disconnect"
                phx-value-mcp={src.mcp}
                phx-value-id={src.id}
                data-confirm={disconnect_confirmation(src)}
              >
                disconnect
              </button>
            </div>
          </article>
        </div>
      </section>

      <div
        :if={@failure_modal}
        id="sync-failure-dialog"
        class="tc-modal-backdrop"
        role="dialog"
        aria-modal="true"
        aria-labelledby="sync-failure-dialog-title"
        aria-describedby="sync-failure-dialog-description"
        data-return-focus={failure_return_focus(@failure_modal.source)}
        phx-hook=".SyncFailureDialog"
      >
        <div class="tc-modal tc-modal-scroll" tabindex="-1" data-dialog-panel>
          <div class="tc-modal-head">
            <div>
              <div class="tc-row-head" style="background:transparent;border:0;padding:0 0 5px">
                SYNC DIAGNOSTICS
              </div>
              <h2 id="sync-failure-dialog-title" class="text-[16px] font-extrabold">
                recent failures · {@failure_modal.source.name}
              </h2>
            </div>
            <span class="tc-pill tc-pill-idle">
              {failure_modal_count(@failure_modal)}
            </span>
          </div>

          <div
            id="sync-failure-dialog-body"
            class="tc-modal-body tc-modal-scroll-region"
            role="region"
            aria-label="Recent sync failures"
            tabindex="0"
          >
            <p id="sync-failure-dialog-description" class="tc-note mb-4">
              Only failed and partial runs are shown: up to 20 per source and resource from the last 30 days. Credential patterns, URL queries, and provider payload fields are removed before storage.
            </p>

            <div id="sync-failure-list" class="tc-sync-failure-list">
              <p :if={@failure_modal.failures == []} class="tc-note">
                No retained failures remain for this source.
              </p>

              <article
                :for={failure <- @failure_modal.failures}
                id={"sync-failure-#{failure.id}"}
                class="tc-sync-failure"
              >
                <header class="tc-sync-failure-head">
                  <div>
                    <span class={["tc-pill", failure_pill(failure.outcome)]}>
                      {failure.outcome}
                    </span>
                    <strong>{failure.resource}</strong>
                  </div>
                  <time datetime={failure_datetime(failure.occurred_at)}>
                    {failure_relative_time(failure.occurred_at)}
                  </time>
                </header>

                <p class="tc-sync-failure-summary">{failure.summary}</p>

                <div class="tc-sync-failure-stats">
                  <span :if={is_integer(failure.row_count)}>
                    rows {failure.row_count}
                  </span>
                  <span :if={is_integer(failure.duration_ms)}>
                    duration {human_duration(failure.duration_ms)}
                  </span>
                </div>

                <ol :if={failure.errors != []} class="tc-sync-failure-components">
                  <li :for={error <- failure.errors}>
                    <div class="tc-sync-failure-component-head">
                      <strong>{failure_component_label(error)}</strong>
                      <span :if={failure_component_status(error)}>
                        {failure_component_status(error)}
                      </span>
                    </div>
                    <p>{failure_value(error, :message) || "unspecified failure"}</p>
                  </li>
                </ol>
              </article>
            </div>
          </div>

          <div class="tc-modal-actions">
            <button
              id="sync-failure-dialog-close"
              type="button"
              class="tc-btn tc-btn-sm"
              phx-click="close_sync_failures"
            >
              close
            </button>
          </div>
        </div>
      </div>

      <div
        :if={@journal_modal?}
        id="whoop-journal-import-dialog"
        class="tc-modal-backdrop"
        role="dialog"
        aria-modal="true"
        aria-labelledby="whoop-journal-import-title"
        aria-describedby="whoop-journal-import-description"
        aria-busy={to_string(@journal_busy?)}
        data-busy={to_string(@journal_busy?)}
        data-return-focus="#data-source-health-whoop-import-journal"
        data-fallback-focus="#whoop-journal-upload-trigger"
        phx-hook=".WhoopJournalImportDialog"
      >
        <div class="tc-modal" tabindex="-1" data-dialog-panel>
          <div class="tc-modal-head">
            <div>
              <div class="tc-row-head" style="background:transparent;border:0;padding:0 0 5px">
                WHOOP JOURNAL
              </div>
              <h2 id="whoop-journal-import-title" class="text-[16px] font-extrabold">
                import WHOOP journal CSV
              </h2>
            </div>
            <span class={["tc-pill", if(@journal_busy?, do: "tc-pill-idle", else: "tc-pill-off")]}>
              {if @journal_busy?, do: "importing", else: "manual"}
            </span>
          </div>

          <div class="tc-modal-body">
            <p id="whoop-journal-import-description" class="tc-note mb-4">
              {@journal_modal_copy}
            </p>

            <.form
              for={%{}}
              id="whoop-journal-import-form"
              phx-change="noop"
              phx-submit="noop"
            >
              <label
                id="whoop-journal-upload-trigger"
                for={@uploads.whoop_journal.ref}
                class="tc-btn tc-btn-primary inline-flex"
                role="button"
                tabindex="0"
              >
                choose CSV
                <.live_file_input
                  upload={@uploads.whoop_journal}
                  class="sr-only"
                  aria-label="WHOOP journal CSV file"
                  aria-describedby="whoop-journal-import-description whoop-journal-import-status"
                />
              </label>
            </.form>

            <div
              id="whoop-journal-import-status"
              class="text-[12px] mt-4"
              role="status"
              aria-live="polite"
            >
              <%= cond do %>
                <% @journal_busy? -> %>
                  importing uploaded CSV…
                <% @journal_result -> %>
                  {journal_result_summary(@journal_result)}
                <% true -> %>
                  select one .csv file to start the import
              <% end %>
            </div>

            <div :for={entry <- @uploads.whoop_journal.entries} class="mt-3 text-[12px] mono">
              <span>{entry.client_name}</span>
              <span class="muted">· {human_size(entry.client_size)} · {entry.progress}%</span>
              <progress
                value={entry.progress}
                max="100"
                style="vertical-align:middle;width:110px;height:6px"
                aria-label={"Upload progress of #{entry.client_name}"}
              >
                {entry.progress}%
              </progress>
              <button
                type="button"
                class="tc-btn-link"
                phx-click="cancel_whoop_journal_upload"
                phx-value-ref={entry.ref}
                aria-label={"Cancel upload of #{entry.client_name}"}
              >
                cancel
              </button>
              <p
                :for={err <- upload_errors(@uploads.whoop_journal, entry)}
                class="text-[11.5px] mt-2"
                style="color:var(--red)"
                role="alert"
              >
                ! {upload_error_to_string(err)}
              </p>
            </div>

            <p
              :for={err <- upload_errors(@uploads.whoop_journal)}
              class="text-[11.5px] mt-2"
              style="color:var(--red)"
              role="alert"
            >
              ! {upload_error_to_string(err)}
            </p>

            <p
              :if={@journal_error}
              id="whoop-journal-import-error"
              class="text-[11.5px] mt-3"
              style="color:var(--red)"
              role="alert"
            >
              ! {@journal_error}
            </p>
          </div>

          <div class="tc-modal-actions">
            <button
              id="whoop-journal-import-close"
              type="button"
              class="tc-btn tc-btn-sm"
              phx-click="close_whoop_journal_import"
              disabled={@journal_busy?}
            >
              close
            </button>
          </div>
        </div>
      </div>

      <.inline_approval_dialog
        :if={@inline_approval}
        approval={@inline_approval}
        ready?={@inline_approval_ready?}
        busy?={@inline_approval_busy?}
        error={@inline_approval_error}
        return_focus={@inline_approval_return_focus}
        fallback_focus={@inline_approval_fallback_focus}
      />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".WhoopJournalImportDialog">
        export default {
          mounted() {
            this.previousBodyOverflow = document.body.style.overflow
            document.body.style.overflow = "hidden"

            const focusables = () => Array.from(this.el.querySelectorAll(
              "a[href], button:not(:disabled), input:not(:disabled), [tabindex]:not([tabindex='-1'])"
            ))

            this.onKeydown = (event) => {
              if (event.key === "Escape") {
                event.preventDefault()
                event.stopPropagation()
                if (this.el.dataset.busy !== "true") this.pushEvent("close_whoop_journal_import", {})
                return
              }
              if (event.key !== "Tab") return
              event.stopPropagation()
              const items = focusables()
              if (items.length === 0) {
                event.preventDefault()
                return
              }
              const first = items[0]
              const last = items[items.length - 1]
              const activeIndex = items.indexOf(document.activeElement)
              if (activeIndex === -1) {
                event.preventDefault()
                ;(event.shiftKey ? last : first).focus()
              } else if (event.shiftKey && document.activeElement === first) {
                event.preventDefault()
                last.focus()
              } else if (!event.shiftKey && document.activeElement === last) {
                event.preventDefault()
                first.focus()
              }
            }

            this.trigger = this.el.querySelector("#whoop-journal-upload-trigger")
            this.onTriggerKeydown = (event) => {
              if (event.key !== "Enter" && event.key !== " ") return
              event.preventDefault()
              event.stopPropagation()
              this.trigger.click()
            }
            if (this.trigger) this.trigger.addEventListener("keydown", this.onTriggerKeydown)

            document.addEventListener("keydown", this.onKeydown, true)
            requestAnimationFrame(() => {
              const target = this.el.querySelector(this.el.dataset.fallbackFocus) || focusables()[0]
              if (target) target.focus()
            })
          },
          destroyed() {
            document.body.style.overflow = this.previousBodyOverflow || ""
            document.removeEventListener("keydown", this.onKeydown, true)
            if (this.trigger) this.trigger.removeEventListener("keydown", this.onTriggerKeydown)
            const target = document.querySelector(this.el.dataset.returnFocus)
            if (target) target.focus()
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".SyncFailureDialog">
        export default {
          mounted() {
            this.previousBodyOverflow = document.body.style.overflow
            document.body.style.overflow = "hidden"

            const focusables = () => Array.from(this.el.querySelectorAll(
              "a[href], button:not(:disabled), input:not(:disabled), [tabindex]:not([tabindex='-1'])"
            ))

            this.onKeydown = (event) => {
              if (event.key === "Escape") {
                event.preventDefault()
                event.stopPropagation()
                this.pushEvent("close_sync_failures", {})
                return
              }
              if (event.key !== "Tab") return
              event.stopPropagation()
              const items = focusables()
              if (items.length === 0) {
                event.preventDefault()
                return
              }
              const first = items[0]
              const last = items[items.length - 1]
              if (event.shiftKey && document.activeElement === first) {
                event.preventDefault()
                last.focus()
              } else if (!event.shiftKey && document.activeElement === last) {
                event.preventDefault()
                first.focus()
              }
            }

            document.addEventListener("keydown", this.onKeydown, true)
            requestAnimationFrame(() => {
              const target = focusables()[0] || this.el.querySelector("[data-dialog-panel]")
              if (target) target.focus()
            })
          },
          destroyed() {
            document.body.style.overflow = this.previousBodyOverflow || ""
            document.removeEventListener("keydown", this.onKeydown, true)
            const target = document.querySelector(this.el.dataset.returnFocus)
            if (target) target.focus()
          }
        }
      </script>
    </.console_layout>
    """
  end

  # token_expired now means "needs reauth" (see the provider status maps). A past
  # access-token expiry that still has a refresh token behind it reads as
  # "auto-refresh", not a misleading "valid 5m ago".
  defp token_line(%{token_expired: true}), do: "expired"

  defp token_line(%{token_expires_at: exp}) when is_integer(exp),
    do: if(exp > System.system_time(:second), do: "valid #{rel_time(exp)}", else: "auto-refresh")

  defp token_line(_), do: "active"

  defp sync_line(%{sync_enabled: false}), do: "automatic sync disabled"
  defp sync_line(%{sync_pending: true}), do: "awaiting fresh sync"
  defp sync_line(%{last_success_at: nil, last_run_at: nil}), do: "not yet"

  defp sync_line(%{last_outcome: :partial, last_run_at: r}) when is_integer(r),
    do: "partial · tried #{rel_time(r)}"

  defp sync_line(%{last_outcome: :failed, last_run_at: r}) when is_integer(r),
    do: "failed · tried #{rel_time(r)}"

  defp sync_line(%{last_success_at: s}) when is_integer(s), do: rel_time(s)
  defp sync_line(%{last_run_at: r}) when is_integer(r), do: "tried #{rel_time(r)}"
  defp sync_line(_), do: "not yet"

  defp flow_line(:inbound), do: "remote → local"
  defp flow_line(:outbound), do: "local → remote"
  defp flow_line(:bidirectional), do: "remote ↔ local"

  defp oauth_connect_action?(%{source_type: :oauth, configured: true, connected: false}),
    do: true

  defp oauth_connect_action?(%{
         source_type: :oauth,
         configured: true,
         connected: true,
         sync_pending: true
       }),
       do: false

  defp oauth_connect_action?(%{
         source_type: :oauth,
         configured: true,
         connected: true,
         sync_enabled: false
       }),
       do: false

  defp oauth_connect_action?(%{source_type: :oauth, configured: true, connected: true} = src),
    do: Map.get(src, :reauthorize_supported, true)

  defp oauth_connect_action?(_src), do: false

  defp connect_action_primary?(%{connected: false}), do: true
  defp connect_action_primary?(%{token_expired: true}), do: true
  defp connect_action_primary?(_src), do: false

  defp connect_label(%{connected: false}), do: "connect"
  defp connect_label(%{token_expired: true}), do: "reconnect"
  defp connect_label(_src), do: "re-authorize"

  defp account?(src), do: Map.get(src, :account) not in [nil, ""]

  defp history?(src), do: not is_nil(get_in(src, [:sync, :backfill]))

  defp details(src) do
    base = Map.get(src, :details, [])

    if whoop_source?(src) do
      base ++ journal_details(src)
    else
      base
    end
  end

  defp whoop_source?(%{mcp: "health", id: "whoop"}), do: true
  defp whoop_source?(_), do: false

  defp journal_details(src) do
    case Map.get(src, :journal_import) || Map.get(src, "journal_import") do
      %{stored_answers: answers, stored_cycles: cycles, last_success_at: ts}
      when is_integer(answers) and is_integer(cycles) and is_integer(ts) ->
        [
          %{
            id: "data-source-health-whoop-journal-data",
            label: "journal data",
            value: count_line(answers, "answer") <> " · " <> count_line(cycles, "cycle")
          },
          %{
            id: "data-source-health-whoop-journal-import",
            label: "last journal import",
            value: rel_time(ts)
          }
        ]

      _ ->
        [
          %{
            id: "data-source-health-whoop-journal-data",
            label: "journal data",
            value: "not imported yet"
          },
          %{
            id: "data-source-health-whoop-journal-import",
            label: "last journal import",
            value: "not yet"
          }
        ]
    end
  end

  defp count_line(count, noun), do: "#{count} #{pluralize(count, noun)}"

  defp normalize_journal_result(result) when is_map(result) do
    repeated? = get_count(result, :repeated_file) > 0
    previous = Map.get(result, :previous_import) || Map.get(result, "previous_import") || %{}

    %{
      repeated?: repeated?,
      processed:
        if(repeated?, do: get_count(previous, :rows_valid), else: get_count(result, :rows_valid)),
      inserted: get_count(result, :questions_inserted),
      updated: get_count(result, :questions_updated),
      unchanged: get_count(result, :questions_unchanged),
      duplicates: get_count(result, :rows_duplicates),
      invalid: get_count(result, :rows_invalid),
      conflicts: get_count(result, :rows_conflicts),
      unmapped: get_count(result, :unmapped_questions)
    }
  end

  defp normalize_journal_result(_),
    do: %{
      repeated?: false,
      processed: 0,
      inserted: 0,
      updated: 0,
      unchanged: 0,
      duplicates: 0,
      invalid: 0,
      conflicts: 0,
      unmapped: 0
    }

  defp get_count(map, key) do
    Map.get(map, key) || Map.get(map, to_string(key)) || 0
  end

  defp journal_result_summary(result) do
    cond do
      result.repeated? ->
        "already imported · #{result.processed} answers were processed previously · no changes"

      result.inserted + result.updated == 0 ->
        "no changes · #{result.unchanged} answers unchanged#{journal_issue_summary(result)}"

      true ->
        "import complete · #{result.inserted} answers added · #{result.updated} updated · #{result.unchanged} unchanged#{journal_issue_summary(result)}"
    end
  end

  defp journal_issue_summary(result) do
    " · #{result.duplicates} duplicates · #{result.invalid} invalid · #{result.conflicts} conflicts · #{result.unmapped} unmapped"
  end

  defp journal_error(reason) when is_binary(reason), do: reason
  defp journal_error(:file_too_large), do: "That file is larger than the 10 MB import limit."

  defp journal_error({:unsupported_shape, _message}),
    do: "Choose the Journal Entries CSV from the WHOOP export."

  defp journal_error({:invalid_csv, _reason}), do: "That CSV is malformed or incomplete."
  defp journal_error(:no_valid_journal_rows), do: "No valid WHOOP Journal rows were found."
  defp journal_error({:database_error, _reason}), do: "The import could not be stored. Try again."
  defp journal_error(_reason), do: "The WHOOP Journal CSV could not be imported."

  defp audit_journal_result(result) do
    counts = normalize_journal_result(result)
    sha = Map.get(result, :file_sha256) || Map.get(result, "file_sha256") || "unknown"

    "sha256=#{String.slice(sha, 0, 12)} inserted=#{counts.inserted} updated=#{counts.updated} unchanged=#{counts.unchanged} duplicates=#{counts.duplicates} invalid=#{counts.invalid} conflicts=#{counts.conflicts} unmapped=#{counts.unmapped} repeated=#{counts.repeated?}"
  end

  defp human_size(bytes) when is_integer(bytes) and bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp human_size(bytes) when is_integer(bytes) and bytes >= 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  defp human_size(bytes) when is_integer(bytes), do: "#{bytes} B"
  defp human_size(_), do: "unknown size"

  defp upload_error_to_string(:too_large), do: "file is too large"
  defp upload_error_to_string(:too_many_files), do: "select one CSV file"
  defp upload_error_to_string(:not_accepted), do: "select a .csv file"
  defp upload_error_to_string(error), do: inspect(error)

  defp manage_label(src) do
    Map.get(src, :manage_label) || if(src.configured, do: "edit settings", else: "configure")
  end

  defp disconnect_confirmation(%{status_tracked: false} = src) do
    "Disconnect #{src.name}? The stored tokens are forgotten; reconnect to resume access."
  end

  defp disconnect_confirmation(src) do
    "Disconnect #{src.name}? The stored tokens are forgotten; reconnect to resume syncing."
  end

  defp account_line(%{account: account}) when is_binary(account) do
    case String.trim(account) do
      "" -> "not set"
      value -> value
    end
  end

  defp account_line(_), do: "not set"

  defp recent_sync_line(%{status_tracked: false}), do: "outcome not tracked"

  defp recent_sync_line(%{sync: %{incremental: nil}}), do: "not yet"

  defp recent_sync_line(%{sync: %{incremental: %{status: "error", last_run_at: run}}})
       when is_integer(run),
       do: "failed · tried #{rel_time(run)}"

  defp recent_sync_line(%{sync: %{incremental: %{last_success_at: success}}})
       when is_integer(success),
       do: "ok · #{rel_time(success)}"

  defp recent_sync_line(%{sync: %{incremental: %{last_run_at: run}}}) when is_integer(run),
    do: "tried #{rel_time(run)}"

  defp recent_sync_line(%{last_outcome: :partial, last_run_at: run}) when is_integer(run),
    do: "partial · tried #{rel_time(run)}"

  defp recent_sync_line(%{last_error: error, last_run_at: run})
       when is_binary(error) and error != "" and is_integer(run),
       do: "failed · tried #{rel_time(run)}"

  defp recent_sync_line(%{last_success_at: success}) when is_integer(success),
    do: "ok · #{rel_time(success)}"

  defp recent_sync_line(%{last_run_at: run}) when is_integer(run),
    do: "tried #{rel_time(run)}"

  defp recent_sync_line(_src), do: "not yet"

  defp history_line(%{sync: %{backfill: %{complete: true}}}), do: "complete"
  defp history_line(%{sync: %{backfill: %{status: "not_started"}}}), do: "not started"

  defp history_line(%{
         sync: %{
           backfill: %{next_page: next_page, total_pages: total_pages, progress: progress}
         }
       })
       when is_integer(next_page) and is_integer(total_pages) and total_pages > 0 and
              is_number(progress) do
    completed_pages = next_page |> Kernel.-(1) |> max(0) |> min(total_pages)
    "#{round(progress * 100)}% · #{completed_pages}/#{total_pages} pages"
  end

  defp history_line(%{sync: %{backfill: %{status: "error"}}}), do: "incomplete"
  defp history_line(_), do: "in progress"

  defp beeper_writer_lease(%{
         mcp: "crm",
         id: "chat-activity",
         writer_lease: lease
       })
       when is_map(lease),
       do: lease

  defp beeper_writer_lease(_src), do: nil

  defp beeper_writer_fencing_line(src) do
    lease = beeper_writer_lease(src)

    cond do
      lease["protocol_mode"] == "fenced" and is_integer(lease["epoch"]) ->
        "enabled · writer epoch #{lease["epoch"]}"

      lease["protocol_mode"] == "fenced" ->
        "enabled"

      true ->
        "legacy compatibility · awaiting a compatible Companion"
    end
  end

  defp beeper_current_writer_line(src) do
    lease = beeper_writer_lease(src)

    case lease["status"] do
      "held" -> "one compatible Companion holds the lease · identity not exposed"
      "expired" -> "none · previous lease expired"
      "released" -> "none · previous lease released"
      _ -> "none · not claimed"
    end
  end

  defp beeper_writer_lease_line(src) do
    lease = beeper_writer_lease(src)

    case lease["status"] do
      "held" -> "held · expires #{lease_relative_time(lease["lease_expires_at"])}"
      "expired" -> "expired #{lease_relative_time(lease["lease_expires_at"])}"
      "released" -> "released · ready for acquisition"
      _ -> "not claimed"
    end
  end

  defp beeper_writer_note(src) do
    case beeper_writer_lease(src)["status"] do
      "held" ->
        "other compatible installations stay on standby while this server lease is held"

      status when status in ["expired", "released"] ->
        "the next compatible Companion can acquire writer ownership"

      _ ->
        "the first compatible Companion will activate fenced writer ownership"
    end
  end

  defp releaseable_beeper_writer?(src) do
    case beeper_writer_lease(src) do
      %{
        "fencing_active" => true,
        "status" => "held",
        "revision" => revision,
        "epoch" => epoch
      }
      when is_integer(revision) and is_integer(epoch) ->
        true

      _ ->
        false
    end
  end

  defp releaseable_writer_lease?(%{
         "fencing_active" => true,
         "status" => "held",
         "revision" => revision,
         "epoch" => epoch
       })
       when is_integer(revision) and is_integer(epoch),
       do: true

  defp releaseable_writer_lease?(_lease), do: false

  defp current_beeper_writer_lease(groups) do
    groups
    |> Enum.flat_map(& &1.sources)
    |> Enum.find(&(&1.mcp == "crm" and &1.id == "chat-activity"))
    |> case do
      nil -> nil
      source -> beeper_writer_lease(source)
    end
  end

  defp lease_relative_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> rel_time(DateTime.to_unix(datetime))
      _ -> "at an unavailable time"
    end
  end

  defp lease_relative_time(_value), do: "at an unavailable time"

  defp writer_approval_resolution_message(status) when status in ["denied", "expired"],
    do: "Writer release closed elsewhere. The lease was not changed by that request."

  defp writer_approval_resolution_message(_status),
    do: "Writer release resolved elsewhere; ownership status refreshed."

  defp find_source(groups, mcp, id) do
    groups
    |> Enum.flat_map(& &1.sources)
    |> Enum.find(&(&1.mcp == mcp and &1.id == id))
  end

  defp failure_count(src), do: get_in(src, [:failure_history, :count]) || 0

  defp failure_modal_count(%{source: source, failures: failures}) do
    shown = length(failures)
    total = failure_count(source)
    if shown == total, do: "#{shown} retained", else: "showing #{shown} of #{total}"
  end

  defp failure_return_focus(src), do: "#data-source-#{src.mcp}-#{src.id}-failures"

  defp failure_pill("failed"), do: "tc-pill-err"
  defp failure_pill("partial"), do: "tc-pill-idle"
  defp failure_pill(_), do: "tc-pill-off"

  defp failure_relative_time(ms) when is_integer(ms), do: rel_time(div(ms, 1_000))
  defp failure_relative_time(_), do: "time unknown"

  defp failure_datetime(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  end

  defp failure_datetime(_), do: nil

  defp human_duration(ms) when is_integer(ms) and ms < 1_000, do: "#{ms}ms"
  defp human_duration(ms) when is_integer(ms), do: "#{Float.round(ms / 1_000, 1)}s"

  defp failure_component_label(error) do
    [failure_value(error, :resource), failure_value(error, :phase)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
    |> case do
      "" -> failure_value(error, :kind) || "component"
      label -> label
    end
  end

  defp failure_component_status(error) do
    status = failure_value(error, :http_status)
    code = failure_value(error, :provider_code) || failure_value(error, :code)

    [status && "HTTP #{status}", code && "code #{code}"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
    |> case do
      "" -> nil
      value -> value
    end
  end

  defp failure_value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, to_string(key))

  defp failure_value(_, _), do: nil
end
