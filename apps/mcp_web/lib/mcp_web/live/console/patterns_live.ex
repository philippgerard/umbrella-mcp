defmodule McpWeb.Console.PatternsLive do
  @moduledoc """
  Owner-facing trust ledger for persisted cross-domain pattern candidates.

  Discovery truth, machine-owned evidence, and owner review remain separate.
  Only bounded aggregate evidence belongs in this surface.
  """
  use McpWeb, :live_view

  import McpWeb.Console.Components

  alias Mcp.Insights.{DiscoveryWorker, Patterns}
  alias McpWeb.Console.PatternRunDiagnostics
  alias Phoenix.LiveView.JS

  @topic "insights:patterns"
  @page_size 50
  @scan_poll_ms 1_500
  @default_filters %{
    "evidence" => "all",
    "review" => "new",
    "sort" => "strongest"
  }
  @evidence_filters ~w(all tentative recurring robust weakened)
  @review_filters ~w(all new following dismissed)
  @sorts ~w(strongest newest coverage sample_size)
  @preferences ~w(new following dismissed)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Mcp.PubSub, @topic)

    {:ok,
     socket
     |> assign(
       page_title: "Patterns",
       filters: @default_filters,
       filter_form: filter_form(@default_filters),
       cursor: nil,
       cursor_history: [],
       latest_run: nil,
       scan: nil,
       stats: empty_stats(),
       matching_total: 0,
       next_cursor: nil,
       visible_count: 0,
       rows_by_id: %{},
       selected_id: nil,
       selected: nil,
       run_expanded: false,
       run_diagnostics: nil,
       run_diagnostics_error: false,
       load_error: nil,
       status_message: nil,
       status_tone: "info",
       undo: nil,
       focus_pattern_id: nil,
       focus_detail_id: nil
     )
     |> stream_configure(:patterns, dom_id: &pattern_dom_id/1)
     |> stream(:patterns, [])
     |> stream_configure(:run_comparisons, dom_id: &"pattern-run-comparison-#{&1["id"]}")
     |> stream(:run_comparisons, [])
     |> load()}
  end

  @impl true
  def handle_info({:patterns_updated, _run_id}, socket) do
    {:noreply,
     socket
     |> assign(status_message: "Discovery finished. The latest run result has been loaded.")
     |> load()}
  end

  def handle_info({:poll_pattern_scan, scan_id}, socket) do
    if scan_id == scan_id(socket.assigns.scan) do
      {:noreply, poll_scan(socket, scan_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:clear_pattern_focus, id}, socket) do
    if socket.assigns.focus_pattern_id == id do
      {:noreply, assign(socket, focus_pattern_id: nil)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("filter", %{"patterns_filter" => params}, socket) do
    filters = normalize_filters(params, socket.assigns.filters)

    {:noreply,
     socket
     |> assign(
       filters: filters,
       filter_form: filter_form(filters),
       cursor: nil,
       cursor_history: [],
       selected_id: nil
     )
     |> load()}
  end

  def handle_event("reset_filters", _params, socket) do
    {:noreply,
     socket
     |> assign(
       filters: @default_filters,
       filter_form: filter_form(@default_filters),
       cursor: nil,
       cursor_history: [],
       selected_id: nil
     )
     |> load()}
  end

  def handle_event("retry_load", _params, socket) do
    case fetch_snapshot(socket.assigns.filters, socket.assigns.cursor) do
      {:ok, snapshot} ->
        {:noreply,
         socket
         |> assign(
           status_message: "Pattern evidence reloaded.",
           status_tone: "info"
         )
         |> load_snapshot(snapshot)}

      {:error, _reason} ->
        {:noreply, load_failed(socket)}
    end
  end

  def handle_event("next_page", _params, %{assigns: %{next_cursor: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("next_page", _params, socket) do
    {:noreply,
     socket
     |> assign(
       cursor: socket.assigns.next_cursor,
       cursor_history: socket.assigns.cursor_history ++ [socket.assigns.cursor],
       selected_id: nil
     )
     |> load()}
  end

  def handle_event("previous_page", _params, %{assigns: %{cursor_history: []}} = socket),
    do: {:noreply, socket}

  def handle_event("previous_page", _params, socket) do
    previous_cursor = List.last(socket.assigns.cursor_history)

    {:noreply,
     socket
     |> assign(
       cursor: previous_cursor,
       cursor_history: Enum.drop(socket.assigns.cursor_history, -1),
       selected_id: nil
     )
     |> load()}
  end

  def handle_event("select", %{"id" => id}, socket) do
    case socket.assigns.rows_by_id[id] do
      nil ->
        {:noreply, socket}

      pattern ->
        previous_id = socket.assigns.selected_id

        {:noreply,
         socket
         |> assign(
           selected_id: id,
           selected: pattern,
           focus_detail_id: id
         )
         |> restream_selection(previous_id, id)}
    end
  end

  def handle_event("toggle_run_detail", _params, socket) do
    socket = update(socket, :run_expanded, &(!&1))
    offset = (socket.assigns.run_diagnostics || %{})["offset"] || 0

    {:noreply,
     if(socket.assigns.run_expanded, do: load_run_diagnostics(socket, offset), else: socket)}
  end

  def handle_event("retry_run_diagnostics", _params, socket) do
    {:noreply, load_run_diagnostics(socket, 0)}
  end

  def handle_event("previous_run_page", _params, socket) do
    case socket.assigns.run_diagnostics do
      %{"offset" => offset, "limit" => limit} when offset > 0 ->
        {:noreply, load_run_diagnostics(socket, max(offset - limit, 0))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("next_run_page", _params, socket) do
    case socket.assigns.run_diagnostics do
      %{"offset" => offset, "limit" => limit, "total" => total} when offset + limit < total ->
        {:noreply, load_run_diagnostics(socket, offset + limit)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("refresh", _params, socket) do
    if active_scan?(socket.assigns.scan) do
      {:noreply,
       assign(socket,
         status_message: "Discovery is already #{scan_state_label(socket.assigns.scan)}.",
         status_tone: "info"
       )}
    else
      case request_scan() do
        {:ok, scan} ->
          message =
            if truthy?(scan["duplicate"]) do
              "Discovery was already queued; watching the existing request."
            else
              "Discovery queued. This ledger will update when the scan finishes."
            end

          socket =
            assign(socket,
              scan: scan,
              status_message: message,
              status_tone: "info",
              undo: nil
            )

          maybe_schedule_scan_poll(scan)
          {:noreply, socket}

        {:error, _reason} ->
          {:noreply,
           assign(socket,
             status_message: "Discovery could not be queued. Existing evidence is unchanged.",
             status_tone: "error"
           )}
      end
    end
  end

  def handle_event("set_preference", %{"id" => id, "preference" => preference}, socket)
      when preference in @preferences do
    with %{} = pattern <- socket.assigns.rows_by_id[id] || selected_pattern(socket, id),
         previous when previous in @preferences <- pattern["owner_preference"],
         false <- previous == preference,
         {:ok, updated} <- set_preference(id, preference, pattern["updated_at"]) do
      undo = %{
        "id" => id,
        "previous" => previous,
        "current" => preference,
        "expected_updated_at" => updated["updated_at"],
        "label" => summary_text(pattern)
      }

      {:noreply,
       socket
       |> assign(
         undo: undo,
         status_message:
           "#{summary_text(pattern)} changed from #{review_label(previous)} to #{review_label(preference)}.",
         status_tone: "info"
       )
       |> load()}
    else
      true ->
        {:noreply, socket}

      {:error, "pattern candidate changed; refresh and retry"} ->
        {:noreply,
         socket
         |> assign(
           undo: nil,
           status_message:
             "This candidate changed elsewhere. The latest evidence and review choice have been reloaded.",
           status_tone: "error"
         )
         |> load()}

      _ ->
        {:noreply,
         assign(socket,
           status_message: "Review choice could not be saved. No evidence was changed.",
           status_tone: "error"
         )}
    end
  end

  def handle_event("set_preference", _params, socket) do
    {:noreply,
     assign(socket,
       status_message: "That review choice is not valid.",
       status_tone: "error"
     )}
  end

  def handle_event("undo_preference", _params, %{assigns: %{undo: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("undo_preference", _params, socket) do
    %{
      "id" => id,
      "previous" => previous,
      "expected_updated_at" => expected_updated_at,
      "label" => label
    } =
      socket.assigns.undo

    case set_preference(id, previous, expected_updated_at) do
      {:ok, _candidate} ->
        send(self(), {:clear_pattern_focus, id})

        {:noreply,
         socket
         |> assign(
           undo: nil,
           selected_id: id,
           focus_pattern_id: id,
           status_message: "#{label} restored to #{review_label(previous)}.",
           status_tone: "info"
         )
         |> load()}

      {:error, "pattern candidate changed; refresh and retry"} ->
        {:noreply,
         socket
         |> assign(
           undo: nil,
           status_message:
             "Undo was not applied because this candidate changed elsewhere. The latest choice has been reloaded.",
           status_tone: "error"
         )
         |> load()}

      {:error, _reason} ->
        {:noreply,
         assign(socket,
           status_message: "The previous review choice could not be restored.",
           status_tone: "error"
         )}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:patterns} path="~/patterns" flash={@flash}>
      <.prompt path="~/patterns" cmd="insights patterns" />

      <section
        id="patterns-latest-discovery"
        class={[
          "tc-card-strong tc-pattern-discovery",
          latest_tone_class(@latest_run, @scan, @load_error)
        ]}
        aria-labelledby="patterns-latest-title"
      >
        <header class="tc-pattern-discovery-head">
          <div class="tc-pattern-titleline">
            <h2 id="patterns-latest-title">LATEST DISCOVERY</h2>
            <span class={latest_status_class(@latest_run, @scan, @load_error)}>
              {latest_status_label(@latest_run, @scan, @load_error)}
            </span>
          </div>
          <button
            id={discovery_action_id(@load_error)}
            type="button"
            class={["tc-btn", !PatternRunDiagnostics.no_eligible?(@latest_run) && "tc-btn-primary"]}
            phx-click={discovery_action_event(@load_error)}
            phx-disable-with={discovery_action_pending_label(@load_error)}
            disabled={!@load_error && active_scan?(@scan)}
          >
            {discovery_action_label(@load_error, @scan)}
          </button>
        </header>

        <div :if={@load_error} id="patterns-load-error" class="tc-pattern-run-empty" role="alert">
          <strong>Pattern evidence is unavailable.</strong>
          <span>
            The Console could not read the discovery ledger. No status or count is being inferred;
            retry the read without starting a discovery.
          </span>
        </div>

        <div
          :if={!@load_error && is_nil(@latest_run)}
          id="patterns-no-run"
          class="tc-pattern-run-empty"
        >
          <strong>{no_run_title(@scan, @stats)}</strong>
          <span>{no_run_message(@scan, @stats)}</span>
        </div>

        <dl :if={!@load_error && @latest_run} class="tc-pattern-run-facts">
          <.run_fact
            label="last completed"
            value={run_completed_label(@latest_run)}
            datetime={datetime_iso(run_completed_at(@latest_run))}
          />
          <.run_fact
            label="window"
            value={run_window(@latest_run)}
            sub={run_window_days(@latest_run)}
          />
          <.run_fact label="sources" value={run_sources(@latest_run, @stats)} />
          <.run_fact label="eligibility" value={PatternRunDiagnostics.eligibility_label(@latest_run)} />
        </dl>

        <div :if={!@load_error && active_scan?(@scan)} class="tc-pattern-scan-progress">
          <span class="tc-pattern-scan-dot" aria-hidden="true"></span>
          <strong>{scan_state_label(@scan)}</strong>
          <span>{scan_state_message(@scan)}</span>
        </div>

        <div
          :if={!@load_error && terminal_scan_notice(@scan)}
          id="patterns-scan-notice"
          class={["tc-pattern-run-notice", scan_failed?(@scan) && "is-error"]}
          role={if(scan_failed?(@scan), do: "alert", else: nil)}
        >
          {terminal_scan_notice(@scan)}
        </div>

        <div
          :if={!@load_error && @latest_run && latest_run_notice(@latest_run)}
          id="patterns-run-notice"
          class={run_notice_class(@latest_run)}
        >
          {latest_run_notice(@latest_run)}
        </div>

        <PatternRunDiagnostics.summary :if={!@load_error && @latest_run} run={@latest_run} />

        <div :if={!@load_error && @latest_run} class="tc-pattern-run-bottom">
          <div
            :if={run_warnings(@latest_run, @stats) != []}
            class="tc-pattern-run-warnings"
            aria-label="Discovery warnings"
          >
            <p :for={warning <- run_warnings(@latest_run, @stats)}>
              <span aria-hidden="true">▲</span>
              <bdi dir="auto">{warning}</bdi>
            </p>
          </div>

          <div class="tc-pattern-run-footer">
            <span>{candidate_count_label(@latest_run)}</span>
            <button
              id="patterns-run-toggle"
              type="button"
              class="tc-btn-link"
              phx-click="toggle_run_detail"
              aria-expanded={to_string(@run_expanded)}
              aria-controls="patterns-run-detail"
            >
              {if(@run_expanded, do: "hide run details ↑", else: "inspect run »")}
            </button>
          </div>
        </div>

        <div
          :if={!@load_error && @latest_run && @run_expanded}
          id="patterns-run-detail"
        >
          <dl class="tc-pattern-run-detail">
            <.detail_fact label="authority" value={run_authority_label(@latest_run)} />
            <.detail_fact label="lane" value={run_kind_label(@latest_run)} />
            <.detail_fact label="status" value={humanize(run_status(@latest_run))} />
            <.detail_fact label="algorithm" value={run_algorithm(@latest_run)} />
            <.detail_fact label="evidence model" value={run_evidence_model(@latest_run)} />
            <.detail_fact label="source coverage" value={run_coverage(@latest_run, @stats)} />
          </dl>
          <PatternRunDiagnostics.details
            run={@latest_run}
            page={@run_diagnostics}
            error={@run_diagnostics_error}
            comparisons={@streams.run_comparisons}
          />
        </div>
      </section>

      <section
        :if={!@load_error && candidate_total(@stats) > 0}
        id="patterns-axes"
        class="tc-card tc-pattern-axes"
        aria-label="Evidence and review summaries"
      >
        <div class="tc-pattern-axis" aria-labelledby="patterns-evidence-axis-title">
          <h2 id="patterns-evidence-axis-title">EVIDENCE</h2>
          <div class="tc-pattern-axis-values">
            <.axis_stat
              id="patterns-count-active"
              label="active"
              value={evidence_candidate_count(@stats)}
            />
            <.axis_stat
              id="patterns-count-replicated"
              label="replicated"
              value={replicated_count(@stats)}
            />
            <.axis_stat
              id="patterns-count-not-seen"
              label="not seen"
              value={evidence_count(@stats, "weakened")}
            />
          </div>
        </div>
        <div class="tc-pattern-axis" aria-labelledby="patterns-review-axis-title">
          <h2 id="patterns-review-axis-title">REVIEW</h2>
          <div class="tc-pattern-axis-values">
            <.axis_stat
              id="patterns-count-needs-review"
              label="needs review"
              value={review_count(@stats, "new")}
              tone="amber"
            />
            <.axis_stat
              id="patterns-count-following"
              label="following"
              value={review_count(@stats, "following")}
              tone="green"
            />
            <.axis_stat
              id="patterns-count-dismissed"
              label="dismissed"
              value={review_count(@stats, "dismissed")}
              tone="red"
            />
          </div>
        </div>
        <p id="patterns-count-reconciliation" class="tc-pattern-axes-note">
          {count_reconciliation(@stats)} Canonical readiness means a completed run was eligible to
          update this ledger; every pattern remains observational, not causal.
        </p>
      </section>

      <div
        :if={@status_message || @undo}
        id="patterns-feedback"
        class={["tc-pattern-feedback", @status_tone == "error" && "is-error"]}
        role={if(@status_tone == "error", do: "alert", else: "status")}
        aria-live={if(@status_tone == "error", do: "assertive", else: "polite")}
      >
        <span>{@status_message}</span>
        <button
          :if={@undo}
          id="patterns-undo"
          type="button"
          class="tc-btn tc-btn-sm tc-btn-ghost"
          phx-mounted={JS.focus()}
          phx-click={undo_and_focus(@undo["id"])}
          aria-label={"Undo review change for #{@undo["label"]}"}
        >
          undo
        </button>
      </div>

      <section id="patterns-candidates" aria-labelledby="patterns-candidates-title">
        <h2 id="patterns-candidates-title" class="sr-only">Pattern candidates</h2>

        <div
          :if={!@load_error && candidate_total(@stats) == 0}
          id={empty_state_id(@latest_run)}
          class="tc-empty tc-pattern-page-empty"
        >
          <strong>{empty_state_title(@latest_run)}</strong>
          <span>{empty_state_message(@latest_run)}</span>
        </div>

        <div
          :if={!@load_error && candidate_total(@stats) > 0}
          class={["tc-pattern-workspace", is_nil(@selected) && "is-empty"]}
        >
          <div class="tc-card tc-pattern-index">
            <.form
              for={@filter_form}
              id="patterns-filter"
              phx-change="filter"
              class="tc-filterbar tc-pattern-filterbar"
            >
              <div class="tc-pattern-filter-control">
                <.input
                  field={@filter_form[:review]}
                  type="select"
                  label="Review state"
                  class="tc-select strong"
                  options={review_filter_options()}
                />
              </div>
              <div class="tc-pattern-filter-control">
                <.input
                  field={@filter_form[:evidence]}
                  type="select"
                  label="Evidence state"
                  class="tc-select strong"
                  options={evidence_filter_options()}
                />
              </div>
              <div class="tc-pattern-filter-control">
                <.input
                  field={@filter_form[:sort]}
                  type="select"
                  label="Sort order"
                  class="tc-select strong"
                  options={sort_options()}
                />
              </div>
            </.form>

            <a
              :if={@selected}
              id="patterns-skip-detail"
              class="tc-pattern-skip-detail"
              href={"#patterns-detail-title-#{pattern_id(@selected)}"}
            >
              skip to selected details →
            </a>

            <div class="tc-pattern-list-head" aria-hidden="true">
              <span>candidate</span>
              <span>paired days<br />/ window</span>
              <span>last confirmed</span>
              <span></span>
            </div>

            <div
              :if={@visible_count == 0}
              id="patterns-filtered-empty"
              class="tc-pattern-list-empty"
            >
              <strong>No candidates match these filters.</strong>
              <button type="button" class="tc-btn tc-btn-sm" phx-click="reset_filters">
                reset filters
              </button>
            </div>

            <div
              id="patterns-ledger"
              class="tc-pattern-ledger"
              phx-update="stream"
              role="list"
              aria-label="Filtered pattern candidates"
            >
              <article
                :for={{dom_id, pattern} <- @streams.patterns}
                id={dom_id}
                class={[
                  "tc-pattern-row",
                  @selected_id == pattern_id(pattern) && "is-selected",
                  pattern["owner_preference"] == "dismissed" && "is-dismissed"
                ]}
                role="listitem"
                aria-labelledby={"pattern-title-#{pattern_id(pattern)}"}
                data-evidence-state={pattern["evidence_state"]}
                data-owner-preference={pattern["owner_preference"]}
              >
                <button
                  id={"pattern-select-#{pattern_id(pattern)}"}
                  type="button"
                  class="tc-pattern-row-select"
                  phx-click="select"
                  phx-value-id={pattern_id(pattern)}
                  phx-mounted={
                    if(@focus_pattern_id == pattern_id(pattern), do: JS.focus(), else: %JS{})
                  }
                  aria-label={"Inspect #{summary_text(pattern)}"}
                  aria-expanded={to_string(@selected_id == pattern_id(pattern))}
                  aria-controls="patterns-detail"
                  aria-current={if(@selected_id == pattern_id(pattern), do: "true", else: nil)}
                ></button>
                <div class="tc-pattern-row-main">
                  <h3 id={"pattern-title-#{pattern_id(pattern)}"}>
                    <bdi dir="auto">{summary_text(pattern)}</bdi>
                  </h3>
                  <p>
                    <span class={evidence_text_class(pattern)}>Evidence</span>
                    <span aria-hidden="true"> · </span>{evidence_label(pattern)}
                    <span class="tc-pattern-row-review">Review</span>
                    <span aria-hidden="true"> · </span>{review_label(pattern["owner_preference"])}
                  </p>
                </div>
                <div class="tc-pattern-row-pairs">
                  {paired_days(pattern)} / {window_days(pattern)}
                </div>
                <time
                  class="tc-pattern-row-date"
                  datetime={datetime_iso(last_confirmed_at(pattern))}
                >
                  {date_label(last_confirmed_at(pattern))}
                </time>
                <span class="tc-pattern-row-arrow" aria-hidden="true">›</span>
              </article>
            </div>

            <footer class="tc-pattern-list-footer">
              <span>{showing_label(@matching_total, @visible_count, @cursor_history)}</span>
              <div :if={@cursor_history != [] || @next_cursor} class="tc-pattern-pagination">
                <button
                  id="patterns-previous-page"
                  type="button"
                  class="tc-btn tc-btn-sm"
                  phx-click="previous_page"
                  disabled={@cursor_history == []}
                >
                  ← previous
                </button>
                <button
                  id="patterns-next-page"
                  type="button"
                  class="tc-btn tc-btn-sm"
                  phx-click="next_page"
                  disabled={is_nil(@next_cursor)}
                >
                  next →
                </button>
              </div>
            </footer>
          </div>

          <aside
            :if={@selected}
            id="patterns-detail"
            class="tc-card tc-pattern-detail"
            aria-labelledby={"patterns-detail-title-#{pattern_id(@selected)}"}
          >
            <header class="tc-pattern-detail-head">
              <div>
                <button
                  id="patterns-back-to-candidates"
                  type="button"
                  class="tc-btn-link tc-pattern-back"
                  phx-click={JS.focus(to: "#pattern-select-#{pattern_id(@selected)}")}
                >
                  ← candidates
                </button>
                <h3
                  id={"patterns-detail-title-#{pattern_id(@selected)}"}
                  tabindex="-1"
                  phx-mounted={
                    if(@focus_detail_id == pattern_id(@selected), do: JS.focus(), else: %JS{})
                  }
                >
                  <bdi dir="auto">{summary_text(@selected)}</bdi>
                </h3>
              </div>
              <span>Observational association — not causal</span>
            </header>

            <div class="tc-pattern-detail-body">
              <div class="tc-pattern-detail-meta">
                <span>{paired_summary(@selected)}</span>
                <span>
                  last confirmed
                  <time datetime={datetime_iso(last_confirmed_at(@selected))}>
                    {date_label(last_confirmed_at(@selected))}
                  </time>
                </span>
              </div>

              <div :if={legacy_candidate?(@selected)} class="tc-pattern-legacy">
                <strong>Legacy evidence · not verified by the current model.</strong>
                This candidate and its review choice were preserved during migration. Historical
                metrics are context only until a canonical v2 discovery evaluates it.
              </div>

              <div :if={stale_evidence?(@selected)} class="tc-pattern-stale">
                <strong>Not seen in the latest comparable discovery.</strong>
                Values below are retained from the last window where this candidate was observed.
              </div>

              <div
                :if={latest_evaluation_caveat(@selected)}
                id={"pattern-evaluation-caveat-#{pattern_id(@selected)}"}
                class="tc-pattern-evaluation-caveat"
              >
                <strong>Latest canonical evaluation: {latest_evaluation_label(@selected)}</strong>
                {latest_evaluation_caveat(@selected)}
              </div>

              <dl class="tc-pattern-semantic-facts">
                <.detail_fact
                  label="factor"
                  value={factor_label(@selected)}
                  sub={factor_context(@selected)}
                />
                <.detail_fact
                  label="outcome"
                  value={outcome_label(@selected)}
                  sub={outcome_context(@selected)}
                />
                <.detail_fact
                  label="latest evaluation"
                  value={latest_evaluation_label(@selected)}
                  sub={latest_evaluation_date(@selected)}
                />
              </dl>

              <section
                class="tc-pattern-qualified"
                aria-labelledby={"pattern-qualified-title-#{pattern_id(@selected)}"}
              >
                <h4 id={"pattern-qualified-title-#{pattern_id(@selected)}"}>WHY THIS QUALIFIED</h4>
                <ul :if={qualification_checks(@selected) != []}>
                  <li :for={check <- qualification_checks(@selected)} class={check.status}>
                    <span class="tc-pattern-checkmark" aria-hidden="true">
                      {check_icon(check.status)}
                    </span>
                    <span>{check.label}</span>
                    <span class="tc-pattern-check-value">{check.value}</span>
                  </li>
                </ul>
                <p :if={qualification_checks(@selected) == []} class="tc-pattern-no-checks">
                  {qualification_empty_message(@selected)}
                </p>
              </section>

              <section
                :if={history_rows(@selected) != []}
                class="tc-pattern-history"
                aria-labelledby={"pattern-history-title-#{pattern_id(@selected)}"}
              >
                <div class="tc-pattern-history-head">
                  <h4 id={"pattern-history-title-#{pattern_id(@selected)}"}>EVIDENCE HISTORY</h4>
                  <span>{history_scope_label(@selected)}</span>
                </div>
                <p class="tc-pattern-history-hint" aria-hidden="true">
                  scroll horizontally for every evidence column →
                </p>
                <div
                  class="tc-pattern-history-scroll"
                  role="region"
                  tabindex="0"
                  aria-label={history_region_label(@selected)}
                >
                  <table>
                    <caption class="sr-only">{history_region_label(@selected)}</caption>
                    <thead>
                      <tr>
                        <th scope="col">observed</th>
                        <th scope="col">state</th>
                        <th scope="col">paired</th>
                        <th scope="col">association</th>
                        <th scope="col">{significance_label(@selected)}</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={row <- history_rows(@selected)}>
                        <td>{row.observed}</td>
                        <td>{row.state}</td>
                        <td>{row.paired}</td>
                        <td>{row.association}</td>
                        <td>{row.significance}</td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </section>

              <details class="tc-pattern-advanced">
                <summary>advanced evidence and provenance</summary>
                <dl>
                  <.detail_fact label="metric" value={association_metric_label(@selected)} />
                  <.detail_fact label="association" value={association_label(@selected)} />
                  <.detail_fact
                    label={significance_label(@selected)}
                    value={significance_value_label(@selected)}
                  />
                  <.detail_fact label="window" value={pattern_window(@selected)} />
                  <.detail_fact
                    label="factor sources"
                    value={source_list(@selected, "factor_sources")}
                  />
                  <.detail_fact
                    label="outcome sources"
                    value={source_list(@selected, "outcome_sources")}
                  />
                  <.detail_fact label="factor key" value={@selected["factor_key"] || "—"} />
                  <.detail_fact label="outcome key" value={@selected["outcome_key"] || "—"} />
                </dl>
              </details>
            </div>

            <section
              class="tc-pattern-review"
              aria-labelledby={"pattern-review-title-#{pattern_id(@selected)}"}
            >
              <h4 id={"pattern-review-title-#{pattern_id(@selected)}"}>REVIEW</h4>
              <div class="tc-pattern-review-choices" role="group" aria-label="Review choice">
                <.preference_button pattern={@selected} preference="new" label="Needs review" />
                <.preference_button pattern={@selected} preference="following" label="Follow" />
                <.preference_button pattern={@selected} preference="dismissed" label="Dismiss" />
              </div>
              <p>{review_help(@selected["owner_preference"])}</p>
            </section>
          </aside>
        </div>
      </section>
    </.console_layout>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :sub, :string, default: nil
  attr :datetime, :string, default: nil

  defp run_fact(assigns) do
    ~H"""
    <div class="tc-pattern-run-fact">
      <dt>{@label}</dt>
      <dd>
        <time :if={@datetime} datetime={@datetime}>{display(@value)}</time>
        <span :if={!@datetime}>{display(@value)}</span>
        <small :if={@sub}>{@sub}</small>
      </dd>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :tone, :string, default: nil
  attr :id, :string, required: true

  defp axis_stat(assigns) do
    ~H"""
    <div id={@id} class="tc-pattern-axis-stat" data-count={@value}>
      <strong class={@tone}>{display(@value)}</strong>
      <span>{@label}</span>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :sub, :string, default: nil

  defp detail_fact(assigns) do
    ~H"""
    <div>
      <dt>{@label}</dt>
      <dd>
        <bdi dir="auto">{display(@value)}</bdi>
        <small :if={@sub}>({@sub})</small>
      </dd>
    </div>
    """
  end

  attr :pattern, :map, required: true
  attr :preference, :string, required: true
  attr :label, :string, required: true

  defp preference_button(assigns) do
    assigns =
      assign(assigns, :current?, assigns.pattern["owner_preference"] == assigns.preference)

    ~H"""
    <button
      id={"pattern-#{preference_id(@preference)}-#{pattern_id(@pattern)}"}
      type="button"
      class={[
        "tc-pattern-review-choice",
        @current? && "is-current",
        @preference == "dismissed" && "is-danger"
      ]}
      phx-click="set_preference"
      phx-value-id={pattern_id(@pattern)}
      phx-value-preference={@preference}
      aria-pressed={to_string(@current?)}
    >
      <span class="tc-pattern-radio" aria-hidden="true"></span>
      {@label}
    </button>
    """
  end

  defp load(socket) do
    case fetch_snapshot(socket.assigns.filters, socket.assigns.cursor) do
      {:ok, snapshot} -> load_snapshot(socket, snapshot)
      {:error, _reason} -> load_failed(socket)
    end
  end

  defp load_snapshot(socket, snapshot) do
    if truthy?(snapshot["cursor_stale"]) and not is_nil(socket.assigns.cursor) do
      socket
      |> assign(
        cursor: nil,
        cursor_history: [],
        selected_id: nil,
        status_message:
          "Candidates changed while paging, so the ledger restarted at the first page.",
        status_tone: "info"
      )
      |> load()
    else
      do_load_snapshot(socket, snapshot)
    end
  end

  defp do_load_snapshot(socket, snapshot) do
    patterns = normalize_patterns(snapshot["patterns"])
    rows_by_id = Map.new(patterns, &{pattern_id(&1), &1})
    scan = normalize_map(snapshot["scan"])

    if connected?(socket), do: maybe_schedule_scan_poll(scan)

    selected_id =
      if Map.has_key?(rows_by_id, socket.assigns.selected_id) do
        socket.assigns.selected_id
      else
        patterns |> List.first() |> pattern_id()
      end

    socket
    |> assign(
      latest_run: normalize_map(snapshot["latest_run"]),
      scan: scan,
      stats: normalize_stats(snapshot["stats"]),
      matching_total: nonnegative_integer(snapshot["matching_total"], length(patterns)),
      next_cursor: snapshot["next_cursor"],
      visible_count: length(patterns),
      rows_by_id: rows_by_id,
      selected_id: selected_id,
      selected: rows_by_id[selected_id],
      load_error: nil
    )
    |> stream(:patterns, patterns, reset: true)
    |> sync_run_diagnostics()
  end

  defp load_failed(socket) do
    socket
    |> assign(
      latest_run: nil,
      run_diagnostics: nil,
      run_diagnostics_error: false,
      scan: nil,
      stats: empty_stats(),
      matching_total: 0,
      next_cursor: nil,
      visible_count: 0,
      rows_by_id: %{},
      selected_id: nil,
      selected: nil,
      load_error: "Pattern evidence is unavailable.",
      status_message: nil,
      status_tone: "error",
      undo: nil,
      focus_pattern_id: nil,
      focus_detail_id: nil
    )
    |> stream(:patterns, [], reset: true)
    |> stream(:run_comparisons, [], reset: true)
  end

  defp sync_run_diagnostics(socket) do
    run_id = socket.assigns.latest_run && socket.assigns.latest_run["id"]
    loaded_id = socket.assigns.run_diagnostics && socket.assigns.run_diagnostics["run_id"]

    cond do
      run_id && loaded_id == run_id ->
        socket

      run_id && socket.assigns.run_expanded ->
        load_run_diagnostics(socket, 0)

      true ->
        socket
        |> assign(run_diagnostics: nil, run_diagnostics_error: false)
        |> stream(:run_comparisons, [], reset: true)
    end
  end

  defp load_run_diagnostics(socket, offset) do
    run_id = socket.assigns.latest_run && socket.assigns.latest_run["id"]

    case fetch_run_diagnostics(run_id, offset) do
      %{"run_id" => ^run_id, "evidence" => evidence} = page when is_list(evidence) ->
        socket
        |> assign(run_diagnostics: Map.delete(page, "evidence"), run_diagnostics_error: false)
        |> stream(:run_comparisons, evidence, reset: true)

      _ ->
        socket
        |> assign(run_diagnostics: nil, run_diagnostics_error: true)
        |> stream(:run_comparisons, [], reset: true)
    end
  end

  defp fetch_run_diagnostics(run_id, offset) when is_integer(run_id) do
    fetcher =
      Application.get_env(
        :mcp_web,
        :patterns_run_diagnostics_fetcher,
        &Patterns.run_diagnostics/2
      )

    fetcher.(run_id, offset: offset, limit: 25)
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp fetch_run_diagnostics(_run_id, _offset), do: {:error, :not_found}

  defp fetch_snapshot(filters, cursor) do
    snapshot = fetch_snapshot_value(snapshot_opts(filters, cursor), filters)

    case snapshot do
      {:ok, %{} = value} -> {:ok, stringify_keys(value)}
      %{} = value -> {:ok, stringify_keys(value)}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_snapshot}
    end
  rescue
    _error -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp fetch_snapshot_value(opts, filters) do
    case Application.get_env(:mcp_web, :patterns_snapshot_fetcher) do
      fetcher when is_function(fetcher, 1) ->
        fetcher.(opts)

      _ ->
        if Code.ensure_loaded?(Patterns) and function_exported?(Patterns, :console_snapshot, 1) do
          apply(Patterns, :console_snapshot, [opts])
        else
          legacy_snapshot(filters)
        end
    end
  end

  defp snapshot_opts(filters, cursor) do
    [
      limit: @page_size,
      evidence_state: evidence_filter(filters["evidence"]),
      owner_preference: review_filter(filters["review"]),
      include_dismissed: include_dismissed?(filters),
      sort: filters["sort"],
      cursor: cursor
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp legacy_snapshot(filters) do
    patterns =
      Patterns.list_candidates(
        limit: @page_size,
        evidence_state: evidence_filter(filters["evidence"]),
        owner_preference: review_filter(filters["review"]),
        include_dismissed: include_dismissed?(filters)
      )

    %{
      "latest_run" => nil,
      "scan" => nil,
      "stats" => Patterns.stats(),
      "patterns" => patterns,
      "matching_total" => length(patterns),
      "next_cursor" => nil
    }
  end

  defp request_scan do
    response =
      if Code.ensure_loaded?(Patterns) and function_exported?(Patterns, :request_scan, 2) do
        apply(Patterns, :request_scan, [%{}, [origin: "console"]])
      else
        %{} |> DiscoveryWorker.new() |> Oban.insert()
      end

    case response do
      {:ok, %{} = scan} -> {:ok, normalize_scan(scan)}
      %{} = scan -> {:ok, normalize_scan(scan)}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :queue_failed}
    end
  rescue
    _error -> {:error, :queue_failed}
  catch
    _, _ -> {:error, :queue_failed}
  end

  defp normalize_scan(%Oban.Job{} = job) do
    %{
      "scan_id" => "job-#{job.id}",
      "state" => "queued",
      "scan_kind" => "canonical",
      "duplicate" => false
    }
  end

  defp normalize_scan(scan) do
    original = scan

    scan
    |> stringify_keys()
    |> Map.put_new("state", original["status"] || original[:status] || "queued")
    |> Map.put_new(
      "scan_id",
      original["public_id"] || original[:public_id] || original["id"] || original[:id]
    )
  end

  defp poll_scan(socket, scan_id) do
    if Code.ensure_loaded?(Patterns) and function_exported?(Patterns, :scan_status, 1) do
      case apply(Patterns, :scan_status, [scan_id]) do
        {:ok, %{} = scan} -> apply_polled_scan(socket, normalize_scan(scan))
        %{} = scan -> apply_polled_scan(socket, normalize_scan(scan))
        _ -> scan_status_unavailable(socket)
      end
    else
      socket
    end
  rescue
    _error -> scan_status_unavailable(socket)
  catch
    _, _ -> scan_status_unavailable(socket)
  end

  defp apply_polled_scan(socket, scan) do
    if active_scan?(scan) do
      maybe_schedule_scan_poll(scan)
      assign(socket, scan: scan, status_message: scan_state_message(scan), status_tone: "info")
    else
      if scan_failed?(scan) do
        socket
        |> assign(scan: scan, status_message: nil, status_tone: "error")
        |> load()
      else
        socket
        |> assign(
          scan: scan,
          status_message: terminal_scan_message(scan),
          status_tone: "info"
        )
        |> load()
      end
    end
  end

  defp scan_status_unavailable(socket) do
    assign(socket,
      status_message:
        "Live discovery status is unavailable. The latest completed evidence remains visible.",
      status_tone: "error"
    )
  end

  defp maybe_schedule_scan_poll(scan) do
    if ((active_scan?(scan) and scan_id(scan)) && Code.ensure_loaded?(Patterns)) and
         function_exported?(Patterns, :scan_status, 1) do
      Process.send_after(self(), {:poll_pattern_scan, scan_id(scan)}, @scan_poll_ms)
    end
  end

  defp set_preference(id, preference, expected_updated_at) do
    with {:ok, parsed_id} <- parse_id(id) do
      opts =
        if is_integer(expected_updated_at),
          do: [expected_updated_at: expected_updated_at],
          else: []

      Patterns.set_preference(parsed_id, preference, opts)
    end
  rescue
    _error -> {:error, :unavailable}
  end

  defp selected_pattern(socket, id) do
    if socket.assigns.selected_id == id, do: socket.assigns.selected
  end

  defp restream_selection(socket, previous_id, selected_id) do
    [previous_id, selected_id]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce(socket, fn id, socket ->
      case socket.assigns.rows_by_id[id] do
        nil -> socket
        pattern -> stream_insert(socket, :patterns, pattern, update_only: true)
      end
    end)
  end

  defp filter_form(filters), do: to_form(filters, as: :patterns_filter)

  defp normalize_filters(params, previous) do
    review = allowed(params["review"], @review_filters, previous["review"])
    evidence = allowed(params["evidence"], @evidence_filters, previous["evidence"])
    sort = allowed(params["sort"], @sorts, previous["sort"])

    %{
      "review" => review,
      "evidence" => evidence,
      "sort" => sort
    }
  end

  defp allowed(value, allowed, fallback) do
    if value in allowed, do: value, else: fallback
  end

  defp evidence_filter("all"), do: nil
  defp evidence_filter(value) when value in @evidence_filters, do: value
  defp evidence_filter(_value), do: nil

  defp review_filter("all"), do: nil
  defp review_filter(value) when value in @review_filters, do: value
  defp review_filter(_value), do: nil

  defp include_dismissed?(filters), do: filters["review"] in ~w(all dismissed)

  defp review_filter_options do
    [
      {"review: needs review", "new"},
      {"review: following", "following"},
      {"review: dismissed", "dismissed"},
      {"review: all stored", "all"}
    ]
  end

  defp evidence_filter_options do
    [
      {"evidence: all", "all"},
      {"evidence: developing", "tentative"},
      {"evidence: replicated", "recurring"},
      {"evidence: strongest", "robust"},
      {"evidence: not seen", "weakened"}
    ]
  end

  defp sort_options do
    [
      {"sort: strongest first", "strongest"},
      {"sort: newest first", "newest"},
      {"sort: best coverage", "coverage"},
      {"sort: most paired days", "sample_size"}
    ]
  end

  defp normalize_patterns(patterns) when is_list(patterns) do
    patterns
    |> Enum.filter(&is_map/1)
    |> Enum.map(&stringify_keys/1)
    |> Enum.filter(&(not is_nil(&1["id"])))
  end

  defp normalize_patterns(_patterns), do: []

  defp normalize_stats(stats) when is_map(stats) do
    deep_merge(empty_stats(), stringify_keys(stats))
  end

  defp normalize_stats(_stats), do: empty_stats()

  defp empty_stats do
    %{
      "total" => 0,
      "active" => 0,
      "new" => 0,
      "dismissed" => 0,
      "by_evidence_state" => %{
        "tentative" => 0,
        "recurring" => 0,
        "robust" => 0,
        "weakened" => 0
      },
      "by_owner_preference" => %{"new" => 0, "following" => 0, "dismissed" => 0}
    }
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      if is_map(left_value) and is_map(right_value) do
        deep_merge(left_value, right_value)
      else
        right_value
      end
    end)
  end

  defp normalize_map(value) when is_map(value), do: stringify_keys(value)
  defp normalize_map(_value), do: nil

  defp stringify_keys(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {to_string(key), stringify_keys(nested)} end)
  end

  defp stringify_keys(value) when is_list(value), do: Enum.map(value, &stringify_keys/1)
  defp stringify_keys(value), do: value

  defp pattern_dom_id(pattern), do: "pattern-card-#{pattern_id(pattern)}"
  defp pattern_id(nil), do: nil
  defp pattern_id(pattern), do: to_string(pattern["id"])

  defp parse_id(id) when is_integer(id), do: {:ok, id}

  defp parse_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} -> {:ok, int}
      _ -> {:error, :invalid_id}
    end
  end

  defp parse_id(_id), do: {:error, :invalid_id}

  defp summary_text(pattern) do
    summary(pattern)["text"] ||
      "#{factor_label(pattern)} associated with #{outcome_label(pattern)}"
  end

  defp factor_label(pattern),
    do: first_value(pattern, ~w(factor_label factor_name)) || human_key(pattern["factor_key"])

  defp outcome_label(pattern),
    do: first_value(pattern, ~w(outcome_label outcome_name)) || human_key(pattern["outcome_key"])

  defp factor_context(pattern) do
    first_value(pattern, ~w(factor_context factor_domain)) || key_domain(pattern["factor_key"])
  end

  defp outcome_context(pattern) do
    first_value(pattern, ~w(outcome_context outcome_domain)) || key_domain(pattern["outcome_key"])
  end

  defp human_key(nil), do: "Unknown factor"

  defp human_key(key) do
    key
    |> to_string()
    |> String.split(".")
    |> List.last()
    |> String.replace("_", " ")
  end

  defp key_domain(nil), do: "source unavailable"

  defp key_domain(key) do
    key
    |> to_string()
    |> String.split(".")
    |> List.first()
    |> String.replace("_", " ")
  end

  defp evidence_label(pattern) do
    if legacy_candidate?(pattern) do
      "legacy · unverified"
    else
      case pattern["evidence_state"] do
        value when value in ~w(replicated replication_ready recurring robust) -> "replicated"
        value when value in ~w(not_seen stale weakened) -> "not seen"
        value when value in ~w(developing tentative) -> "developing"
        value when is_binary(value) -> humanize(value)
        _ -> "unavailable"
      end
    end
  end

  defp evidence_text_class(pattern) do
    if stale_evidence?(pattern), do: "faint", else: "green"
  end

  defp readiness_state(pattern) do
    case pattern["readiness"] do
      value when is_binary(value) -> value
      value when is_map(value) -> value["state"] || value["status"] || value["label"]
      _ -> nil
    end
  end

  defp stale_evidence?(pattern) do
    freshness = pattern["freshness"]

    pattern["evidence_state"] == "weakened" or
      readiness_state(pattern) in ~w(not_seen stale weakened) or
      freshness in ~w(stale not_seen weakened) or
      (is_map(freshness) and freshness["state"] in ~w(stale not_seen weakened))
  end

  defp review_label("new"), do: "needs review"
  defp review_label("following"), do: "following"
  defp review_label("dismissed"), do: "dismissed"
  defp review_label(value) when is_binary(value), do: humanize(value)
  defp review_label(_value), do: "unavailable"

  defp preference_id("following"), do: "follow"
  defp preference_id("dismissed"), do: "dismiss"
  defp preference_id(preference), do: preference

  defp review_help("following"),
    do: "Following keeps this pattern on your attention list for later evidence updates."

  defp review_help("dismissed"),
    do: "Dismissed candidates are hidden by default. Dismissal does not alter machine evidence."

  defp review_help(_preference),
    do:
      "Needs review keeps this candidate in the review queue. Your choice never changes its evidence."

  defp paired_days(pattern), do: nonnegative_integer(first_value(pattern, ~w(n paired_days)), 0)

  defp window_days(pattern) do
    first_value(pattern, ~w(window_days possible_days)) ||
      date_span_days(pattern["window_from"], pattern["window_to"]) || "—"
  end

  defp paired_summary(pattern) do
    days = paired_days(pattern)
    window = window_days(pattern)

    coverage =
      case coverage_ratio(pattern) do
        nil -> ""
        ratio -> " (#{percent_label(ratio)})"
      end

    "#{days} paired #{pluralize(days, "day")} of #{window}#{coverage}"
  end

  defp last_confirmed_at(pattern) do
    if stale_evidence?(pattern) do
      pattern["last_seen"] || first_value(pattern, ~w(last_confirmed observed_at))
    else
      first_value(pattern, ~w(last_confirmed observed_at)) || pattern["last_seen"]
    end
  end

  defp pattern_window(pattern) do
    from = pattern["window_from"] || "?"
    to = pattern["window_to"] || "?"
    "#{from} — #{to}"
  end

  defp source_list(pattern, key) do
    values = first_value(pattern, [key]) |> List.wrap() |> Enum.filter(&is_binary/1)

    case values do
      [] when key == "outcome_sources" -> pattern["source_key"] || "not retained"
      [] -> "not retained"
      list -> Enum.join(list, ", ")
    end
  end

  defp association(pattern),
    do:
      number(
        first_value(
          pattern,
          ~w(adjusted_spearman_r adjusted_level_spearman_r spearman_r association effect_size)
        )
      )

  defp significance_value(pattern) do
    number(first_value(pattern, ~w(familywise_p q_value q)))
  end

  defp significance_kind(pattern) do
    cond do
      not is_nil(first_value(pattern, ["familywise_p"])) -> :familywise
      not is_nil(first_value(pattern, ~w(q_value q))) -> :legacy_q
      evidence_model_version(pattern) >= 2 -> :familywise
      true -> :legacy_q
    end
  end

  defp significance_label(pattern) do
    if significance_kind(pattern) == :familywise,
      do: "family-wise p-value",
      else: "legacy q-value"
  end

  defp association_metric_label(pattern) do
    if not is_nil(first_value(pattern, ["adjusted_spearman_r"])),
      do: "Adjusted Spearman rank association",
      else: "Spearman rank association"
  end

  defp coverage_ratio(pattern),
    do: number(first_value(pattern, ~w(coverage_ratio coverage paired_coverage)))

  defp association_label(pattern) do
    case association(pattern) do
      nil -> "—"
      value -> signed_decimal(value, 3)
    end
  end

  defp significance_value_label(pattern) do
    case significance_value(pattern) do
      nil -> "—"
      value when value < 0.001 -> "<0.001"
      value -> decimal(value, 3)
    end
  end

  defp qualification_checks(pattern) do
    structured = first_value(pattern, ~w(qualification_checks checks))

    cond do
      legacy_candidate?(pattern) -> []
      is_list(structured) and structured != [] -> Enum.flat_map(structured, &normalize_check/1)
      true -> inferred_checks(pattern)
    end
  end

  defp qualification_empty_message(pattern) do
    if legacy_candidate?(pattern) do
      "Legacy qualification checks are intentionally not projected as current-model proof."
    else
      "No structured qualification checks were retained for this candidate."
    end
  end

  defp normalize_check(check) when is_map(check) do
    check = stringify_keys(check)
    label = check["label"] || check["name"]

    if is_binary(label) do
      [
        %{
          status: check_status(check["status"] || check["passed"]),
          label: label,
          value: display(check["value"] || check["detail"])
        }
      ]
    else
      []
    end
  end

  defp normalize_check(_check), do: []

  defp inferred_checks(pattern) do
    evidence = evidence(pattern)
    readiness = nested_map(evidence, "readiness")
    training = nested_map(evidence, "training")
    holdout = nested_map(evidence, "holdout")

    []
    |> maybe_readiness_check(readiness, evidence)
    |> maybe_source_identity_check(evidence)
    |> maybe_training_check(training, evidence)
    |> maybe_holdout_check(holdout)
    |> maybe_adjusted_direction_check(evidence)
    |> maybe_confirmation_check(pattern)
  end

  defp maybe_readiness_check(checks, readiness, evidence) do
    n = number(readiness["n"] || evidence["n"])
    coverage = number(readiness["coverage"] || evidence["coverage"])
    months = number(readiness["covered_months"])
    training_n = number(readiness["training_n"])
    holdout_n = number(readiness["holdout_n"])

    if n && coverage && months do
      segment =
        if training_n && holdout_n,
          do: " · #{round(training_n)} training / #{round(holdout_n)} holdout",
          else: ""

      checks ++
        [
          %{
            status: "pass",
            label: "Paired-day coverage and month spread",
            value:
              "#{round(n)} paired · #{percent_label(coverage)} · #{round(months)} covered months#{segment}"
          }
        ]
    else
      checks
    end
  end

  defp maybe_source_identity_check(checks, evidence) do
    factor_sources = string_list(evidence["factor_sources"])
    outcome_sources = string_list(evidence["outcome_sources"])

    if factor_sources != [] && outcome_sources != [] do
      checks ++
        [
          %{
            status: "pass",
            label: "Source identity retained for replication",
            value:
              "factor: #{Enum.join(factor_sources, ", ")} · outcome: #{Enum.join(outcome_sources, ", ")}"
          }
        ]
    else
      checks
    end
  end

  defp maybe_training_check(checks, training, evidence) do
    status = training["status"]
    familywise_p = number(training["familywise_p"] || evidence["familywise_p"])

    if status == "training_passed" && familywise_p do
      checks ++
        [
          %{
            status: "pass",
            label: "Training family-wise test passed",
            value: "p = #{significance_number_label(familywise_p)}"
          }
        ]
    else
      checks
    end
  end

  defp maybe_holdout_check(checks, holdout) do
    status = holdout["status"]
    familywise_p = number(holdout["familywise_p"])

    cond do
      status == "holdout_passed" && familywise_p ->
        checks ++
          [
            %{
              status: "pass",
              label: "Temporal holdout passed",
              value: "family-wise p = #{significance_number_label(familywise_p)}"
            }
          ]

      is_binary(status) ->
        checks ++
          [
            %{
              status: "warn",
              label: "Developing evidence · temporal holdout not confirmed",
              value: humanize(status)
            }
          ]

      true ->
        checks
    end
  end

  defp maybe_adjusted_direction_check(checks, evidence) do
    adjusted = number(evidence["adjusted_spearman_r"])
    direction = evidence["direction"]

    if adjusted && direction in ~w(positive negative) do
      agrees? =
        (adjusted > 0 && direction == "positive") || (adjusted < 0 && direction == "negative")

      checks ++
        [
          %{
            status: if(agrees?, do: "pass", else: "warn"),
            label: "Adjusted association direction",
            value: "#{direction} · adjusted r = #{signed_decimal(adjusted, 3)}"
          }
        ]
    else
      checks
    end
  end

  defp maybe_confirmation_check(checks, pattern) do
    count = pattern["confirmation_count"]

    if is_integer(count) && count > 0 do
      robust? = pattern["evidence_state"] == "robust"

      checks ++
        [
          %{
            status: if(robust?, do: "pass", else: "info"),
            label: "Separated canonical confirmations",
            value:
              if(robust?,
                do:
                  "#{count} · confirmed through #{pattern["confirmed_through"] || "retained window"}",
                else: "#{count} · awaiting a separated forward confirmation"
              )
          }
        ]
    else
      checks
    end
  end

  defp nested_map(map, key) do
    if is_map(map[key]), do: map[key], else: %{}
  end

  defp string_list(value), do: value |> List.wrap() |> Enum.filter(&is_binary/1)

  defp history_rows(pattern) do
    pattern
    |> history_entries()
    |> Enum.take(-5)
    |> Enum.reverse()
    |> Enum.map(fn raw ->
      row = stringify_keys(raw)
      row_summary = if(is_map(row["summary"]), do: row["summary"], else: %{})

      %{
        observed: date_label(row["at"] || row["observed_at"] || row["window_to"]),
        state:
          evidence_history_label(
            row["to_evidence_state"] || row["evidence_state"] || row["event"]
          ),
        paired: display(row_summary["n"] || row["n"]),
        association:
          metric_label(row_summary["spearman_r"] || row["spearman_r"] || row["association"]),
        significance:
          significance_number_label(
            row_summary["familywise_p"] || row["familywise_p"] || row_summary["q_value"] ||
              row["q_value"]
          )
      }
    end)
  end

  defp history_entries(pattern) do
    pattern
    |> first_value(["evidence_history"])
    |> then(&(&1 || pattern["history"] || []))
    |> List.wrap()
    |> Enum.filter(&is_map/1)
  end

  defp history_scope_label(pattern) do
    total = length(history_entries(pattern))
    "latest #{min(total, 5)} of #{total}"
  end

  defp history_region_label(pattern) do
    "Evidence history, #{history_scope_label(pattern)} retained evaluations; scroll horizontally for every column"
  end

  defp evidence_history_label(nil), do: "observed"
  defp evidence_history_label(value), do: humanize(to_string(value))

  defp check_status(true), do: "pass"
  defp check_status(false), do: "warn"
  defp check_status(value) when value in ~w(pass passed ok true), do: "pass"
  defp check_status(value) when value in ~w(fail failed warning warn false), do: "warn"
  defp check_status(_value), do: "info"

  defp check_icon("pass"), do: "✓"
  defp check_icon("warn"), do: "▲"
  defp check_icon(_status), do: "·"

  defp summary(pattern) do
    canonical = pattern["canonical_evidence"]

    cond do
      is_map(pattern["current_summary"]) -> pattern["current_summary"]
      is_map(canonical) and is_map(canonical["summary"]) -> canonical["summary"]
      true -> %{}
    end
  end

  defp evidence(pattern) do
    canonical = pattern["canonical_evidence"]

    cond do
      is_map(pattern["current_evidence"]) -> pattern["current_evidence"]
      is_map(canonical) and is_map(canonical["evidence"]) -> canonical["evidence"]
      true -> %{}
    end
  end

  defp evidence_model_version(pattern) do
    value =
      pattern["evidence_model_version"] ||
        get_in(pattern, ["canonical_evidence", "evidence_model_version"]) ||
        get_in(pattern, ["canonical_run", "evidence_model_version"])

    if is_integer(value), do: value, else: 1
  end

  defp legacy_candidate?(pattern), do: evidence_model_version(pattern) < 2

  defp latest_evaluation(pattern) do
    cond do
      is_map(pattern["latest_evidence"]) -> pattern["latest_evidence"]
      is_map(pattern["latest_evaluation"]) -> pattern["latest_evaluation"]
      is_map(pattern["canonical_evidence"]) -> pattern["canonical_evidence"]
      true -> %{}
    end
  end

  defp latest_evaluation_label(pattern) do
    case latest_evaluation(pattern)["decision"] do
      "hit" ->
        if latest_hit_holdout_confirmed?(pattern),
          do: "confirmed hit",
          else: "training signal; holdout not confirmed"

      "comparable_miss" ->
        "comparable miss"

      "contradiction" ->
        "opposite direction observed"

      "not_evaluable" ->
        "not evaluable"

      nil ->
        "not retained"

      value ->
        humanize(value)
    end
  end

  defp latest_evaluation_date(pattern) do
    evaluation = latest_evaluation(pattern)

    case evaluation["observed_at"] do
      nil -> nil
      value -> date_label(value)
    end
  end

  defp latest_evaluation_caveat(pattern) do
    evaluation = latest_evaluation(pattern)

    case evaluation["decision"] do
      "hit" ->
        if latest_hit_holdout_confirmed?(pattern) do
          nil
        else
          if pattern["evidence_state"] in ["recurring", "robust"] do
            "The latest observation passed training checks but did not pass temporal holdout. The stronger retained evidence was not replaced."
          else
            "The latest observation passed training checks but did not pass temporal holdout. This remains developing evidence."
          end
        end

      "comparable_miss" ->
        count = nonnegative_integer(pattern["comparable_miss_count"], 1)

        if pattern["evidence_state"] == "weakened" do
          "Separated comparable windows have now missed this association #{count} times. Its evidence state is not seen."
        else
          "This comparable window did not reproduce the association. #{count} miss is recorded; the retained positive evidence has not been weakened."
        end

      "contradiction" ->
        count = nonnegative_integer(pattern["contradiction_count"], 1)

        "This comparable window pointed in the opposite direction. #{count} contradiction is pending; the retained direction has not been replaced."

      "not_evaluable" ->
        reason = get_in(evaluation, ["evidence", "reason"]) || "readiness or comparability checks"

        "The latest canonical window could not evaluate this candidate (#{humanize(reason)}). Retained evidence remains unchanged."

      _ ->
        nil
    end
  end

  defp latest_hit_holdout_confirmed?(pattern) do
    evaluation = latest_evaluation(pattern)
    payload = normalize_map(evaluation["evidence"]) || %{}

    get_in(payload, ["holdout", "status"]) == "holdout_passed" or
      get_in(payload, ["evaluation", "holdout_status"]) == "holdout_passed" or
      evaluation["holdout_status"] == "holdout_passed"
  end

  defp first_value(pattern, keys) do
    maps = [
      summary(pattern),
      evidence(pattern),
      normalize_map(pattern["readiness"]) || %{},
      pattern
    ]

    Enum.find_value(keys, fn key ->
      Enum.find_value(maps, fn map ->
        case Map.get(map, key) do
          nil -> nil
          value -> value
        end
      end)
    end)
  end

  defp evidence_candidate_count(stats) do
    nonnegative_integer(stats["evidence_candidates"] || stats["active"], 0)
  end

  defp replicated_count(stats) do
    case stats["replicated"] do
      value when is_integer(value) and value >= 0 -> value
      _ -> evidence_count(stats, "recurring") + evidence_count(stats, "robust")
    end
  end

  defp candidate_total(stats), do: nonnegative_integer(stats["total"], 0)

  defp evidence_count(stats, state) do
    nonnegative_integer(get_in(stats, ["by_evidence_state", state]), 0)
  end

  defp review_count(stats, state) do
    direct = if(state == "new", do: stats["new"], else: nil)
    nonnegative_integer(direct || get_in(stats, ["by_owner_preference", state]), 0)
  end

  defp count_reconciliation(stats) do
    stored = candidate_total(stats)
    active = evidence_candidate_count(stats)
    not_seen = evidence_count(stats, "weakened")
    replicated = replicated_count(stats)

    review_total =
      Enum.sum(Enum.map(~w(new following dismissed), &review_count(stats, &1)))

    review_scope =
      if review_total == stored do
        "Review counts cover the same #{stored} stored #{pluralize(stored, "record")}."
      else
        "Review counts currently cover #{review_total} of #{stored} stored records."
      end

    replicated_verb = if replicated == 1, do: "is", else: "are"

    "#{stored} stored = #{active} active + #{not_seen} not seen; #{replicated} active #{pluralize(replicated, "record")} #{replicated_verb} replicated. #{review_scope}"
  end

  defp run_completed_at(run),
    do: run["scan_completed_at"] || run["completed_at"] || run["updated_at"]

  defp run_completed_label(run), do: timestamp_label(run_completed_at(run))

  defp run_window(run) do
    from = run["window_from"] || "?"
    to = run["window_to"] || "?"
    "#{date_label(from)} — #{date_label(to)}"
  end

  defp run_window_days(run) do
    case date_span_days(run["window_from"], run["window_to"]) do
      nil -> nil
      days -> "#{days} completed #{pluralize(days, "day")}"
    end
  end

  defp run_algorithm(run), do: display(run["algorithm_version"] || "—")

  defp run_evidence_model(run), do: display(run["evidence_model_version"] || "legacy")

  defp run_sources(run, _stats) do
    sources = run_source_aggregates(run)
    ready = Enum.count(sources, &(&1["state"] == "ready"))
    unavailable = Enum.count(sources, &(&1["state"] != "ready"))

    if sources != [] do
      "#{ready} #{pluralize(ready, "source")} supplied data · #{unavailable} did not"
    else
      "not reported"
    end
  end

  defp run_coverage(run, _stats) do
    coverage =
      run
      |> run_source_aggregates()
      |> Enum.map(&number(&1["coverage"]))
      |> Enum.reject(&is_nil/1)
      |> median()

    if coverage, do: "#{percent_label(coverage)} source-day median", else: "not reported"
  end

  defp run_source_aggregates(run) do
    run["source_aggregates"]
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.map(&stringify_keys/1)
  end

  defp run_readiness(run, stats) do
    cond do
      is_map(run["readiness"]) -> run["readiness"]
      is_map(stats["readiness"]) -> stats["readiness"]
      true -> stats
    end
  end

  defp run_warnings(run, stats) do
    readiness = run_readiness(run, stats)

    explicit =
      run["warnings"] || readiness["warnings"] || readiness["unavailable_details"] ||
        readiness["unavailable_source_details"] || []

    source_warnings =
      run
      |> run_source_aggregates()
      |> Enum.reject(&(&1["state"] == "ready"))

    (List.wrap(explicit) ++ source_warnings)
    |> Enum.flat_map(&warning_text/1)
    |> Enum.uniq()
    |> Enum.take(4)
  end

  defp warning_text(value) when is_binary(value), do: [humanize(value)]

  defp warning_text(%{} = warning) do
    warning = stringify_keys(warning)

    cond do
      is_binary(warning["message"]) ->
        [warning["message"]]

      is_binary(warning["source"]) and is_binary(warning["reason"]) ->
        ["#{warning["source"]} unavailable (#{humanize(warning["reason"])})"]

      is_binary(warning["source"]) ->
        ["#{warning["source"]} unavailable"]

      is_binary(warning["source_name"]) ->
        reason = warning["reason_code"] || warning["state"] || "unavailable"
        ["#{warning["source_name"]} unavailable (#{humanize(reason)})"]

      true ->
        []
    end
  end

  defp warning_text(_value), do: []

  defp candidate_count_label(run) do
    count = nonnegative_integer(run["candidate_count"], 0)
    "#{count} #{pluralize(count, "candidate")} observed in this run"
  end

  defp run_status(run), do: to_string(run["status"] || "unknown")
  defp run_failed?(run), do: run_status(run) in ~w(failed error)

  defp run_authoritative?(run) do
    case Map.fetch(run, "authoritative") do
      {:ok, value} ->
        truthy?(value)

      :error ->
        truthy?(run["canonical_run"]) or
          (run_status(run) == "completed" and run_kind(run) == "canonical")
    end
  end

  defp run_kind(run) do
    run["scan_kind"] || run["kind"] || get_in(run, ["metadata", "scan_kind"]) || "unknown"
  end

  defp run_kind_label(run), do: humanize(to_string(run_kind(run)))

  defp run_authority_label(run) do
    if run_authoritative?(run),
      do: "canonical readiness passed; eligible to update the ledger",
      else: "canonical readiness did not pass"
  end

  defp latest_status_label(_run, _scan, load_error) when is_binary(load_error),
    do: "UNAVAILABLE"

  defp latest_status_label(run, scan, _load_error) do
    cond do
      active_scan?(scan) ->
        String.upcase(scan_state_label(scan))

      scan_failed?(scan) && is_nil(run) ->
        "FAILED · NO EVIDENCE"

      scan_failed?(scan) ->
        "LATEST ATTEMPT FAILED"

      is_nil(run) ->
        "NEVER RUN"

      run_authoritative?(run) ->
        "SCAN COMPLETED"

      run_status(run) == "completed" && PatternRunDiagnostics.no_eligible?(run) ->
        "SCAN COMPLETED · NO COMPARISONS ELIGIBLE"

      run_status(run) == "completed" && run_kind(run) == "canonical" ->
        "SCAN COMPLETED · EVIDENCE UNCHANGED"

      run_kind(run) == "canonical" ->
        "#{String.upcase(run_status(run))} · EVIDENCE UNCHANGED"

      true ->
        "#{String.upcase(run_status(run))} · DIAGNOSTIC ONLY"
    end
  end

  defp latest_status_class(run, scan, load_error) do
    [
      "tc-pill tc-pattern-run-status",
      cond do
        load_error -> "tc-pill-err"
        active_scan?(scan) -> "tc-pill-idle"
        scan_failed?(scan) -> "tc-pill-err"
        is_nil(run) -> "tc-pill-off"
        run_failed?(run) -> "tc-pill-err"
        run_authoritative?(run) -> "tc-pill-ok"
        true -> "tc-pill-idle"
      end
    ]
  end

  defp latest_tone_class(run, scan, load_error) do
    cond do
      load_error -> "is-error"
      active_scan?(scan) -> "is-working"
      scan_failed?(scan) -> "is-error"
      run && run_failed?(run) -> "is-error"
      run && !run_authoritative?(run) -> "is-warning"
      true -> nil
    end
  end

  defp latest_run_notice(run) do
    case run_status(run) do
      "partial" ->
        "This run was partial and is not authoritative. Existing canonical evidence was not weakened."

      "failed" ->
        "This discovery failed. No candidate evidence or review choice was changed."

      "error" ->
        "This discovery failed. No candidate evidence or review choice was changed."

      "completed" ->
        completed_run_notice(run)

      _ ->
        "This run has an unrecognized status and is not treated as authoritative."
    end
  end

  defp completed_run_notice(run) do
    cond do
      run_authoritative?(run) ->
        nil

      run_kind(run) == "diagnostic" ->
        "This diagnostic run was isolated from canonical evidence and owner review."

      run_kind(run) == "canonical" ->
        if PatternRunDiagnostics.no_eligible?(run) do
          "No comparisons met the data requirements for analysis. Your existing patterns are unchanged."
        else
          "This run could not update the saved evidence. Your existing patterns are unchanged; inspect the run for source availability and check results."
        end

      true ->
        "This completed run is not authoritative and did not replace canonical evidence."
    end
  end

  defp run_notice_class(run), do: ["tc-pattern-run-notice", run_failed?(run) && "is-error"]

  defp no_run_title(scan, stats) do
    cond do
      active_scan?(scan) -> "First discovery in progress"
      scan_failed?(scan) -> "First discovery failed"
      candidate_total(stats) > 0 -> "No canonical v2 discovery has completed"
      true -> "No discovery has completed yet"
    end
  end

  defp no_run_message(scan, stats) do
    cond do
      active_scan?(scan) ->
        "There is no completed evidence to show yet. This card will update when the queued scan finishes."

      scan_failed?(scan) ->
        "The attempt produced no evidence. Existing review state is unchanged; refresh to try again."

      candidate_total(stats) > 0 ->
        "Preserved legacy candidates are shown below as unverified until a canonical v2 run evaluates them."

      true ->
        "Refresh evidence to run the first bounded, aggregate-only discovery."
    end
  end

  defp empty_state_id(nil), do: "patterns-empty-never-run"

  defp empty_state_id(run) do
    if run_status(run) == "completed",
      do: "patterns-empty-completed",
      else: "patterns-empty-no-evidence"
  end

  defp empty_state_title(nil), do: "No candidates yet"

  defp empty_state_title(run) do
    cond do
      PatternRunDiagnostics.no_eligible?(run) -> "No comparisons are eligible yet"
      run_status(run) == "completed" -> "Latest discovery completed with no candidates"
      run_status(run) == "partial" -> "No canonical candidates are available"
      run_status(run) == "failed" -> "No candidate evidence is available"
      true -> "No candidates are available"
    end
  end

  defp empty_state_message(nil),
    do: "Run discovery first; zero candidates is not being treated as a completed result."

  defp empty_state_message(run) do
    case run_status(run) do
      "completed" ->
        if PatternRunDiagnostics.no_eligible?(run),
          do:
            "Review the data requirements above. This run could not test for patterns in the available history.",
          else: "The completed window produced zero candidates that met the evidence checks."

      "partial" ->
        "The latest read was incomplete and could not establish authoritative evidence."

      "failed" ->
        "The latest attempt failed without changing candidate evidence."

      _ ->
        "No authoritative candidate evidence can be shown."
    end
  end

  defp scan_id(nil), do: nil
  defp scan_id(scan), do: scan["scan_id"] || scan["public_id"] || scan["id"]

  defp scan_state(scan) when is_map(scan),
    do: to_string(scan["state"] || scan["status"] || "unknown")

  defp scan_state(_scan), do: "unknown"

  defp active_scan?(scan),
    do: scan_state(scan) in ~w(accepted queued available scheduled running retrying)

  defp scan_failed?(scan), do: scan_state(scan) in ~w(failed error cancelled discarded)

  defp scan_state_label(scan) do
    case scan_state(scan) do
      "accepted" -> "queued"
      "available" -> "queued"
      "scheduled" -> "queued"
      state -> humanize(state)
    end
  end

  defp scan_state_message(scan) do
    case scan_state(scan) do
      state when state in ~w(accepted queued available scheduled) ->
        "Discovery is queued; persisted evidence has not changed yet."

      "running" ->
        "Discovery is reading bounded aggregates and evaluating candidates."

      "retrying" ->
        "Discovery will retry after a recoverable failure. Existing evidence is unchanged."

      _ ->
        "Discovery status changed."
    end
  end

  defp terminal_scan_message(scan) do
    if scan_failed?(scan) do
      "Discovery failed. Existing evidence and review choices are unchanged."
    else
      "Discovery completed. The latest evidence has been loaded."
    end
  end

  defp terminal_scan_notice(scan) do
    case scan_state(scan) do
      "failed" ->
        summary = scan && scan["error_summary"]

        if is_binary(summary) and summary != "" do
          "Latest discovery failed (#{summary}). Existing evidence and review choices are unchanged."
        else
          "Latest discovery failed. Existing evidence and review choices are unchanged."
        end

      "cancelled" ->
        "Latest discovery was cancelled. Existing evidence and review choices are unchanged."

      "discarded" ->
        "Latest discovery was discarded. Existing evidence and review choices are unchanged."

      _ ->
        nil
    end
  end

  defp discovery_action_id(load_error),
    do: if(is_binary(load_error), do: "patterns-retry-load", else: "patterns-refresh")

  defp discovery_action_event(load_error),
    do: if(is_binary(load_error), do: "retry_load", else: "refresh")

  defp discovery_action_pending_label(load_error),
    do: if(is_binary(load_error), do: "retrying…", else: "queuing…")

  defp discovery_action_label(load_error, scan) do
    cond do
      is_binary(load_error) -> "retry ledger read"
      active_scan?(scan) -> scan_state_label(scan)
      true -> "refresh evidence"
    end
  end

  defp showing_label(total, visible, history) do
    start = if visible == 0, do: 0, else: length(history) * @page_size + 1
    finish = if visible == 0, do: 0, else: start + visible - 1
    "showing #{start}–#{finish} of #{total} candidates"
  end

  defp undo_and_focus(id) do
    JS.push("undo_preference")
    |> JS.focus(to: "#pattern-select-#{id}")
  end

  defp date_span_days(from, to) when is_binary(from) and is_binary(to) do
    with {:ok, from_date} <- Date.from_iso8601(String.slice(from, 0, 10)),
         {:ok, to_date} <- Date.from_iso8601(String.slice(to, 0, 10)) do
      max(Date.diff(to_date, from_date) + 1, 0)
    else
      _ -> nil
    end
  end

  defp date_span_days(_from, _to), do: nil

  defp date_label(nil), do: "—"

  defp date_label(value) when is_integer(value) do
    case datetime_from_unix(value) do
      {:ok, datetime} -> Calendar.strftime(datetime, "%d %b %Y") |> String.upcase()
      _ -> "—"
    end
  end

  defp date_label(value) when is_binary(value) do
    case Date.from_iso8601(String.slice(value, 0, 10)) do
      {:ok, date} -> Calendar.strftime(date, "%d %b %Y") |> String.upcase()
      _ -> value
    end
  end

  defp date_label(_value), do: "—"

  defp timestamp_label(nil), do: "—"

  defp timestamp_label(value) when is_integer(value) do
    case datetime_from_unix(value) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%d %b %Y · %H:%M UTC") |> String.upcase()

      _ ->
        "—"
    end
  end

  defp timestamp_label(value) when is_binary(value) do
    iso = if String.contains?(value, "T"), do: value, else: String.replace(value, " ", "T")
    iso = if String.ends_with?(iso, "Z"), do: iso, else: iso <> "Z"

    case DateTime.from_iso8601(iso) do
      {:ok, datetime, _offset} ->
        Calendar.strftime(datetime, "%d %b %Y · %H:%M UTC") |> String.upcase()

      _ ->
        value
    end
  end

  defp timestamp_label(_value), do: "—"

  defp datetime_iso(nil), do: nil

  defp datetime_iso(value) when is_integer(value) do
    case datetime_from_unix(value) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      _ -> nil
    end
  end

  defp datetime_iso(value) when is_binary(value) do
    cond do
      String.length(value) == 10 -> value
      String.contains?(value, "T") -> value
      true -> String.replace(value, " ", "T") <> "Z"
    end
  end

  defp datetime_iso(_value), do: nil

  defp datetime_from_unix(value) when value > 99_999_999_999,
    do: DateTime.from_unix(value, :millisecond)

  defp datetime_from_unix(value), do: DateTime.from_unix(value)

  defp truthy?(value), do: value in [true, 1, "1", "true", "yes"]

  defp nonnegative_integer(value, _fallback) when is_integer(value) and value >= 0, do: value
  defp nonnegative_integer(_value, fallback), do: fallback

  defp number(value) when is_integer(value), do: value / 1
  defp number(value) when is_float(value), do: value
  defp number(_value), do: nil

  defp median([]), do: nil

  defp median(values) do
    sorted = Enum.sort(values)
    middle = div(length(sorted), 2)

    if rem(length(sorted), 2) == 1 do
      Enum.at(sorted, middle)
    else
      (Enum.at(sorted, middle - 1) + Enum.at(sorted, middle)) / 2
    end
  end

  defp percent_label(value) when is_number(value) do
    percent = if abs(value) <= 1, do: value * 100, else: value
    "#{round(percent)}%"
  end

  defp decimal(value, places) when is_integer(value), do: decimal(value / 1, places)

  defp decimal(value, places) when is_float(value),
    do: :erlang.float_to_binary(value, decimals: places)

  defp signed_decimal(value, places) when value > 0, do: "+" <> decimal(value, places)
  defp signed_decimal(value, places), do: decimal(value, places)

  defp metric_label(nil), do: "—"
  defp metric_label(value) when is_number(value), do: signed_decimal(value, 3)
  defp metric_label(value), do: display(value)

  defp significance_number_label(nil), do: "—"
  defp significance_number_label(value) when is_number(value) and value < 0.001, do: "<0.001"
  defp significance_number_label(value) when is_number(value), do: decimal(value, 3)
  defp significance_number_label(value), do: display(value)

  defp display(nil), do: "—"
  defp display(value) when is_binary(value), do: value
  defp display(value) when is_integer(value), do: to_string(value)
  defp display(value) when is_float(value), do: decimal(value, 3)
  defp display(value) when is_boolean(value), do: to_string(value)
  defp display(value) when is_list(value), do: Enum.map_join(value, ", ", &display/1)
  defp display(_value), do: "—"

  defp humanize(value) do
    value
    |> to_string()
    |> String.replace("_", " ")
    |> String.replace("-", " ")
  end
end
