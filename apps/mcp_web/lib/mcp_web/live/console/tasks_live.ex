defmodule McpWeb.Console.TasksLive do
  @moduledoc """
  Scheduled tasks — the Console face of the cron context. A task is a cron job:
  a recurring (cron expression) or one-shot schedule that fires one allowlisted
  action with a payload. With the agent wake endpoint configured, the built-in
  "prompt" action turns this into scheduled natural-language tasks ("read my
  inbox at 8, send me a summary"). Cards over `Mcp.Cron`: create,
  edit, enable/disable, run-now (async via Oban), delete, per-job run history.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components
  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]

  alias McpWeb.Console.{ApprovalComponents, InlineApproval}

  @task_approval_tools ~w(
    cron.schedule_create
    cron.schedule_update
    cron.schedule_delete
    cron.schedule_run_now
  )
  @inline_approval_tools @task_approval_tools

  # The tz library exposes no zone enumeration, so the timezone field is a
  # datalist (dropdown feel + free text) over the common zones; anything else
  # can still be typed and is validated fail-closed by the backend.
  @tz_suggestions ~w(
    UTC Europe/Berlin Europe/Rome Europe/London Europe/Paris Europe/Madrid
    Europe/Amsterdam Europe/Zurich Europe/Vienna Europe/Stockholm Europe/Lisbon
    Europe/Athens Europe/Istanbul America/New_York America/Chicago America/Denver
    America/Los_Angeles America/Toronto America/Sao_Paulo America/Mexico_City
    Asia/Tokyo Asia/Shanghai Asia/Hong_Kong Asia/Singapore Asia/Seoul
    Asia/Kolkata Asia/Dubai Asia/Jerusalem Australia/Sydney Australia/Melbourne
    Pacific/Auckland Africa/Cairo Africa/Johannesburg
  )

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)
  @weekdays ~w(sun mon tue wed thu fri sat)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())
    end

    {:ok,
     socket
     |> assign(
       page_title: "Tasks",
       editing_id: nil,
       history_id: nil,
       payload_id: nil,
       runs: [],
       new_kind: "cron",
       edit_kind: "cron",
       tz_suggestions: @tz_suggestions
     )
     |> InlineApproval.init()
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
        put_flash(socket, :info, resolution_message(summary[:status]))
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, socket}

  defp load(socket) do
    actions = Mcp.Cron.Actions.list()
    jobs = Mcp.Cron.list_jobs()

    assign(socket,
      jobs: jobs,
      stats: stats(jobs),
      actions: actions,
      prompt_available: Enum.any?(actions, &(&1["name"] == "prompt")),
      owner: Mcp.Auth.Config.owner_username()
    )
  end

  # Header stats. list_jobs orders by next_run_at (NULLs last), so the first
  # enabled job with a next_run_at IS the next one due. last_run_at is always
  # SQLite "YYYY-MM-DD HH:MM:SS" (UTC), so a lexicographic max is the most recent.
  defp stats(jobs) do
    last =
      jobs
      |> Enum.filter(&is_binary(&1["last_run_at"]))
      |> Enum.max_by(& &1["last_run_at"], fn -> nil end)

    %{
      total: length(jobs),
      enabled: Enum.count(jobs, &(&1["enabled"] == 1)),
      next: Enum.find(jobs, &(&1["enabled"] == 1 and is_binary(&1["next_run_at"]))),
      last: last
    }
  end

  # ── events ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("create", %{"job" => params}, socket) do
    base =
      params
      |> Map.take(["name", "action", "payload", "agent"])
      |> clean()
      |> Map.put_new("agent", "console")

    with {:ok, sched} <- schedule_from(params, :create),
         {:ok, effect} <- Mcp.Cron.prepare_create_effect(Map.merge(base, sched)) do
      {:noreply,
       stage_effect(
         socket,
         "cron.schedule_create",
         effect,
         "Task \"#{effect["job"]["name"]}\" creation"
       )}
    else
      {:error, msg} -> {:noreply, put_flash(socket, :error, msg)}
    end
  end

  # The schedule-kind select swaps the cron dropdowns for the datetime picker;
  # LiveView preserves user-edited inputs inside a phx-change form on re-render.
  def handle_event("create_change", %{"job" => %{"kind" => kind}}, socket),
    do: {:noreply, assign(socket, new_kind: kind)}

  def handle_event("create_change", _params, socket), do: {:noreply, socket}

  def handle_event("edit_change", %{"job" => %{"kind" => kind}}, socket),
    do: {:noreply, assign(socket, edit_kind: kind)}

  def handle_event("edit_change", _params, socket), do: {:noreply, socket}

  def handle_event("toggle", %{"agent" => agent, "name" => name, "to" => to}, socket) do
    case Mcp.Cron.prepare_update_effect(agent, name, %{"enabled" => to == "on"}) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(
           socket,
           "cron.schedule_update",
           effect,
           "Task \"#{name}\" #{if(to == "on", do: "enable", else: "disable")}",
           source: :toggle
         )}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  # Resolve the current definition before staging so approval is bound to the
  # exact action and payload the owner reviewed. Execution hard-fails on drift.
  def handle_event("run_now", %{"id" => id}, socket) do
    job = Enum.find(socket.assigns.jobs, &(&1["id"] == String.to_integer(id)))

    case job && Mcp.Cron.prepare_run_now_effect(job["agent"], job["name"]) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(
           socket,
           "cron.schedule_run_now",
           effect,
           "Immediate run of task \"#{job["name"]}\""
         )}

      nil ->
        {:noreply, put_flash(socket, :error, "That task no longer exists.")}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("delete", %{"agent" => agent, "name" => name}, socket) do
    case Mcp.Cron.prepare_existing_effect(agent, name) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(socket, "cron.schedule_delete", effect, "Task \"#{name}\" deletion")}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    id = String.to_integer(id)
    job = Enum.find(socket.assigns.jobs, &(&1["id"] == id))

    {:noreply, assign(socket, editing_id: id, edit_kind: (job && job["schedule_kind"]) || "cron")}
  end

  def handle_event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, editing_id: nil)}

  def handle_event("save_edit", %{"job" => params}, socket) do
    {agent, name} = {params["agent"], params["name"]}

    base = %{
      "action" => params["action"],
      # payload stays even when blanked — clearing the prompt is a valid edit.
      "payload" => params["payload"] || ""
    }

    with {:ok, sched} <- schedule_from(params, :edit),
         {:ok, effect} <-
           Mcp.Cron.prepare_update_effect(agent, name, Map.merge(base, sched)) do
      {:noreply,
       socket
       |> assign(editing_id: nil)
       |> stage_effect("cron.schedule_update", effect, "Task \"#{name}\" update", source: :edit)}
    else
      {:error, msg} -> {:noreply, put_flash(socket, :error, msg)}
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
         |> put_flash(:info, "Task change discarded.")}

      {:error, _reason, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "That task request is no longer pending.")}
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
         |> put_flash(:error, "That task approval expired. Submit the change again.")}

      {:error, reason, socket} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Task approval could not start — #{InlineApproval.reason_text(reason)}."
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
         |> put_flash(:info, resolution_message(status))}

      {:terminal_error, socket, :drift} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Task changed since review. Nothing was applied; submit a fresh change."
         )}

      {:terminal_error, socket, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Task approval failed — #{InlineApproval.reason_text(reason)}. Nothing was applied."
         )}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @inline_approval_tools)}
  end

  def handle_event("history", %{"id" => id}, socket) do
    id = String.to_integer(id)

    if socket.assigns.history_id == id do
      {:noreply, assign(socket, history_id: nil, runs: [])}
    else
      {:noreply, assign(socket, history_id: id, runs: Mcp.Cron.recent_runs(id, 20))}
    end
  end

  # The payload/prompt is often paragraphs long — collapsed by default so a
  # page full of tasks stays scannable.
  def handle_event("payload", %{"id" => id}, socket) do
    id = String.to_integer(id)
    {:noreply, assign(socket, payload_id: if(socket.assigns.payload_id == id, do: nil, else: id))}
  end

  defp stage_effect(socket, tool, effect, label, opts \\ []) do
    open? = ApprovalComponents.inline_approval?(tool, effect)
    {return_focus, fallback_focus} = approval_focus(tool, effect, opts)

    {:ok, socket, _row, _disposition} =
      InlineApproval.stage(socket, tool, effect, @task_approval_tools,
        open?: open?,
        return_focus: return_focus,
        fallback_focus: fallback_focus
      )

    if open?, do: socket, else: put_flash(socket, :info, "#{label} staged in Approvals.")
  end

  defp approval_focus("cron.schedule_create", _effect, _opts),
    do: {"#task-create-submit", "#task-create-submit"}

  defp approval_focus("cron.schedule_update", effect, opts) do
    id = effect["job_id"]

    if opts[:source] == :edit do
      {"#task-edit-open-#{id}", "#task-create-submit"}
    else
      {"#task-toggle-#{id}", "#task-create-submit"}
    end
  end

  defp approval_focus("cron.schedule_run_now", effect, _opts),
    do: {"#task-run-now-#{effect["job_id"]}", "#new-name"}

  defp approval_focus("cron.schedule_delete", effect, _opts),
    do: {"#task-delete-#{effect["job_id"]}", "#new-name"}

  defp approval_focus(_tool, _effect, _opts), do: {nil, nil}

  defp resolution_message(status) when status in ["denied", "expired"],
    do: "Task approval closed elsewhere. Nothing changed."

  defp resolution_message(_status),
    do: "Task approval resolved elsewhere; task state refreshed."

  # Blank fields must be ABSENT, not "", so defaults apply (e.g. agent "console").
  defp clean(params) do
    params
    |> Enum.map(fn {k, v} -> {k, if(is_binary(v), do: String.trim(v), else: v)} end)
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new()
  end

  # ── schedule form controls ──────────────────────────────────────────────────

  # Build the schedule attrs from the structured controls. kind "once": the
  # datetime-local value is interpreted in the task's timezone and converted to
  # the backend's UTC ISO8601 contract; an empty datetime keeps the current
  # schedule on edit and is an error on create. Any other kind: join the five
  # cron dropdowns into the canonical expression (backend re-validates).
  defp schedule_from(%{"kind" => "once"} = p, mode) do
    tz = tz_of(p)

    case String.trim(p["run_at_local"] || "") do
      "" when mode == :create ->
        {:error, "Pick a date and time for the one-shot run."}

      "" ->
        {:ok, %{"timezone" => tz}}

      local ->
        with {:ok, iso} <- local_to_utc(local, tz),
             do: {:ok, %{"run_at" => iso, "timezone" => tz}}
    end
  end

  defp schedule_from(p, _mode) do
    cron =
      ~w(cron_minute cron_hour cron_dom cron_month cron_dow)
      |> Enum.map_join(" ", &String.trim(p[&1] || "*"))

    {:ok, %{"cron" => cron, "timezone" => tz_of(p)}}
  end

  defp tz_of(p) do
    case String.trim(p["timezone"] || "") do
      "" -> "UTC"
      tz -> tz
    end
  end

  # datetime-local submits "YYYY-MM-DDTHH:MM[:SS]" with no zone. DST edges: an
  # ambiguous wall time takes the earlier instant, a gap the first valid one.
  defp local_to_utc(local, tz) do
    naive_str = if byte_size(local) == 16, do: local <> ":00", else: local

    case NaiveDateTime.from_iso8601(naive_str) do
      {:ok, naive} ->
        case from_naive(naive, tz) do
          {:ok, dt} ->
            {:ok,
             dt
             |> DateTime.shift_zone!("Etc/UTC")
             |> DateTime.truncate(:second)
             |> DateTime.to_iso8601()}

          {:error, _} ->
            {:error, "Invalid IANA timezone: #{tz}"}
        end

      _ ->
        {:error, "Invalid date/time: #{local}"}
    end
  end

  defp from_naive(naive, tz) do
    case DateTime.from_naive(naive, tz) do
      {:ok, dt} -> {:ok, dt}
      {:ambiguous, first, _second} -> {:ok, first}
      {:gap, _just_before, just_after} -> {:ok, just_after}
      {:error, _} = e -> e
    end
  end

  # Five structured selects instead of a raw cron string. Each offers "*", the
  # field's range, and (minute/hour) the common steps; a value from an existing
  # expression that isn't offered (lists, ranges) is injected as an extra option
  # so editing never mangles a hand-written schedule.
  defp cron_selects(parts) do
    [
      {"minute", ["*", "*/5", "*/10", "*/15", "*/30" | Enum.map(0..59, &to_string/1)]},
      {"hour", ["*", "*/2", "*/3", "*/6", "*/12" | Enum.map(0..23, &to_string/1)]},
      {"dom", ["*" | Enum.map(1..31, &to_string/1)]},
      {"month", ["*" | Enum.map(1..12, &to_string/1)]},
      {"dow", ["*" | Enum.map(0..6, &to_string/1)]}
    ]
    |> Enum.zip(parts)
    |> Enum.map(fn {{field, opts}, current} ->
      {field, if(current in opts, do: opts, else: [current | opts]), current}
    end)
  end

  defp cron_parts(expr) do
    case String.split(expr || "", ~r/\s+/, trim: true) do
      [_, _, _, _, _] = parts -> parts
      _ -> ["0", "8", "*", "*", "*"]
    end
  end

  defp cron_field_label("dom"), do: "day"
  defp cron_field_label("dow"), do: "weekday"
  defp cron_field_label(field), do: field

  defp cron_option_label(_field, "*"), do: "* every"

  defp cron_option_label("month", v) do
    case Integer.parse(v) do
      {n, ""} when n in 1..12 -> "#{v} · #{Enum.at(@months, n - 1)}"
      _ -> v
    end
  end

  defp cron_option_label("dow", v) do
    case Integer.parse(v) do
      {n, ""} when n in 0..6 -> "#{v} · #{Enum.at(@weekdays, n)}"
      _ -> v
    end
  end

  defp cron_option_label(_field, v), do: v

  # ── formatting ──────────────────────────────────────────────────────────────

  # jobs carry ISO8601 UTC ("2026-07-11T08:00:00Z"); SQLite datetime('now')
  # columns (last_run_at, runs.fired_at) carry "2026-07-11 08:00:00" — normalize
  # both, render relative via the shared helper.
  # A SQLite datetime → relative string; the parse + drift-prone nil label now live
  # in the shared Console.Components.rel_time_sqlite/2 (tasks render an absent time
  # as "—").
  defp ts(s), do: rel_time_sqlite(s, "—")

  defp schedule_label(%{"schedule_kind" => "cron"} = j),
    do: "#{j["cron_expr"]} · #{j["timezone"] || "UTC"}"

  defp schedule_label(j), do: "once at #{j["run_at"]}"

  # ── render ──────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:tasks} path="~/tasks" flash={@flash}>
      <.prompt path="~/tasks" cmd="tasks ls --schedule" />

      <datalist id="tz-options">
        <option :for={tz <- @tz_suggestions} value={tz}></option>
      </datalist>

      <.cmd_note>
        a task fires an allowlisted action on a schedule (cron or one-shot) with a payload ·
        the built-in "prompt" action wakes the external agent with the payload as a
        natural-language prompt · run history keeps the last 100 outcomes per task
      </.cmd_note>

      <div class="tc-statgrid grid grid-cols-2 sm:grid-cols-4 mb-6">
        <.stat label="TASKS" value={to_string(@stats.total)} sub="scheduled" />
        <.stat
          label="ENABLED"
          value={to_string(@stats.enabled)}
          sub="will fire"
          tone={if(@stats.enabled > 0, do: "green")}
        />
        <.stat
          label="NEXT_RUN"
          value={if(@stats.next, do: ts(@stats.next["next_run_at"]), else: "—")}
          sub={@stats.next && @stats.next["name"]}
        />
        <.stat
          label="LAST_OUTCOME"
          value={(@stats.last && @stats.last["last_status"]) || "—"}
          sub={@stats.last && @stats.last["name"]}
          tone={if(@stats.last && @stats.last["last_status"] == "ok", do: "green")}
        />
      </div>

      <p :if={!@prompt_available} class="tc-note" style="color:var(--amber)" role="note">
        # prompt action unavailable — set the agent wake endpoint
        (lethe/api_url + lethe/api_token) in
        <.link navigate="/settings" class="green" style="text-decoration:underline">
          [s] settings
        </.link>
        to schedule natural-language tasks
      </p>

      <.section_title>› schedule_task</.section_title>
      <form
        id="task-create"
        phx-submit="create"
        phx-change="create_change"
        class="tc-card-strong tc-card-pad text-sm mb-7"
      >
        <p class="muted text-[12px] mb-4">
          # name the task, pick an action, then choose recurring (the five cron fields) or a
          one-shot date · times run in the task's timezone · payload is what the action
          receives — for "prompt" it is the instruction the external agent executes
        </p>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-[13px] mb-3">
          <div>
            <label class="tc-label" for="new-name">name</label>
            <input
              type="text"
              id="new-name"
              name="job[name]"
              placeholder="morning-brief"
              class="tc-input"
              required
            />
          </div>
          <div>
            <label class="tc-label" for="new-action">action</label>
            <select id="new-action" name="job[action]" class="tc-select">
              <option :for={a <- @actions} value={a["name"]} selected={a["name"] == "prompt"}>
                {a["name"]} · {a["type"]}
              </option>
            </select>
          </div>
          <div>
            <label class="tc-label" for="new-kind">schedule</label>
            <select id="new-kind" name="job[kind]" class="tc-select">
              <option value="cron" selected={@new_kind == "cron"}>recurring · cron</option>
              <option value="once" selected={@new_kind == "once"}>run once</option>
            </select>
          </div>
          <div>
            <label class="tc-label" for="new-tz">timezone (IANA, blank = UTC)</label>
            <input
              type="text"
              id="new-tz"
              name="job[timezone]"
              placeholder="Europe/Berlin"
              list="tz-options"
              autocomplete="off"
              class="tc-input"
            />
          </div>
          <div>
            <label class="tc-label" for="new-agent">agent (grouping label, blank = console)</label>
            <input
              type="text"
              id="new-agent"
              name="job[agent]"
              placeholder="console"
              class="tc-input"
            />
          </div>
        </div>

        <div :if={@new_kind == "cron"} class="grid grid-cols-2 sm:grid-cols-5 gap-[13px] mb-3">
          <div :for={{field, options, current} <- cron_selects(cron_parts(nil))}>
            <label class="tc-label" for={"new-cron-#{field}"}>{cron_field_label(field)}</label>
            <select id={"new-cron-#{field}"} name={"job[cron_#{field}]"} class="tc-select">
              <option :for={o <- options} value={o} selected={o == current}>
                {cron_option_label(field, o)}
              </option>
            </select>
          </div>
        </div>

        <div :if={@new_kind == "once"} class="mb-3" style="max-width:320px">
          <label class="tc-label" for="new-run-at">run once at (in the task's timezone)</label>
          <input type="datetime-local" id="new-run-at" name="job[run_at_local]" class="tc-input" />
        </div>

        <label class="tc-label" for="new-payload">payload / prompt</label>
        <textarea
          id="new-payload"
          name="job[payload]"
          rows="8"
          class="tc-input mb-3"
          style="width:100%"
          placeholder="Read my inbox for anything important and send me a short summary."
        ></textarea>
        <div class="flex flex-wrap items-center gap-[13px]">
          <button
            id="task-create-submit"
            type="submit"
            class="tc-btn tc-btn-primary"
            disabled={@actions == []}
          >
            › schedule
          </button>
          <span :if={@actions == []} class="faint text-[12px]">
            no actions configured — set the agent wake endpoint in settings or the ACTIONS env
          </span>
        </div>
      </form>

      <.section_title>
        scheduled_tasks <span class="dim">// {length(@jobs)} {pluralize(length(@jobs), "task")}</span>
      </.section_title>

      <p :if={@jobs == []} class="tc-empty mb-7">
        ∅ no scheduled tasks yet — create one above
      </p>

      <div class="flex flex-col gap-3 mb-7">
        <div
          :for={j <- @jobs}
          class="tc-card"
          id={"task-#{j["id"]}"}
          data-enabled={to_string(j["enabled"] == 1)}
          style={if(j["enabled"] != 1, do: "opacity:.68")}
        >
          <div
            class="flex flex-wrap items-center gap-x-[9px] gap-y-1"
            style="padding:12px 20px;background:var(--row);border-bottom:1.5px solid var(--line)"
          >
            <span class="text-[14px] font-extrabold green">{j["name"]}</span>
            <span class="text-[11.5px] faint mono">{j["agent"]}/</span>
            <span class={[
              "tc-pill",
              if(j["enabled"] == 1, do: "tc-pill-ok", else: "tc-pill-off")
            ]}>
              {if j["enabled"] == 1, do: "enabled", else: "disabled"}
            </span>
            <span class="text-[11.5px] muted" title={j["enabled"] == 1 && j["next_run_at"]}>
              next {if j["enabled"] == 1, do: ts(j["next_run_at"]), else: "—"}
            </span>
            <span style="flex:1"></span>
            <span class="text-[11.5px] mono muted">#{j["id"]}</span>
          </div>

          <div :if={@editing_id != j["id"]} class="tc-card-pad" style="padding:10px 20px 12px">
            <div class="text-[12.5px] mb-2" style="overflow-wrap:anywhere">
              <span class="mono">{j["action"]}</span>
              <span class="muted">·</span>
              <span class="mono">{schedule_label(j)}</span>
              <span class="muted">· last</span>
              <span class={run_status_class(j["last_status"])}>
                {j["last_status"] || "never"}
              </span>
              <span class="muted" title={j["last_run_at"]}>
                {ts(j["last_run_at"])} · {j["run_count"]} runs
              </span>
            </div>

            <div
              :if={j["last_status"] == "error" and j["last_detail"] not in [nil, ""]}
              class="text-[11.5px] mono mb-3"
              style="color:var(--red)"
              role="alert"
            >
              ! {j["last_detail"]}
            </div>

            <div class="flex flex-wrap items-center gap-[13px]">
              <button
                :if={j["enabled"] == 1}
                id={"task-run-now-#{j["id"]}"}
                class="tc-btn-link"
                phx-click="run_now"
                phx-value-id={j["id"]}
                data-confirm={"Run \"#{j["name"]}\" now? The action runs for real."}
                aria-label={"Run task #{j["name"]} now"}
              >
                run now
              </button>
              <button
                id={"task-edit-open-#{j["id"]}"}
                class="tc-btn-link"
                phx-click="edit"
                phx-value-id={j["id"]}
                aria-label={"Edit task #{j["name"]}"}
              >
                edit
              </button>
              <button
                :if={j["payload"] not in [nil, ""]}
                class="tc-btn-link"
                phx-click="payload"
                phx-value-id={j["id"]}
                aria-expanded={to_string(@payload_id == j["id"])}
                aria-controls={"task-payload-#{j["id"]}"}
                aria-label={"Payload of task #{j["name"]}"}
              >
                {if @payload_id == j["id"], do: "hide payload", else: "payload"}
              </button>
              <button
                class="tc-btn-link"
                phx-click="history"
                phx-value-id={j["id"]}
                aria-expanded={to_string(@history_id == j["id"])}
                aria-controls={"task-history-#{j["id"]}"}
                aria-label={"Run history of task #{j["name"]}"}
              >
                {if @history_id == j["id"], do: "hide history", else: "history"}
              </button>
              <button
                id={"task-toggle-#{j["id"]}"}
                class="tc-btn-link"
                phx-click="toggle"
                phx-value-agent={j["agent"]}
                phx-value-name={j["name"]}
                phx-value-to={if j["enabled"] == 1, do: "off", else: "on"}
                aria-label={"#{if j["enabled"] == 1, do: "Disable", else: "Enable"} task #{j["name"]}"}
              >
                {if j["enabled"] == 1, do: "disable", else: "enable"}
              </button>
              <button
                id={"task-delete-#{j["id"]}"}
                class="tc-btn-link tc-btn-link-danger"
                phx-click="delete"
                phx-value-agent={j["agent"]}
                phx-value-name={j["name"]}
                data-confirm={"Delete task \"#{j["name"]}\"?"}
                aria-label={"Delete task #{j["name"]}"}
              >
                delete
              </button>
            </div>

            <div
              :if={@payload_id == j["id"] and j["payload"] not in [nil, ""]}
              id={"task-payload-#{j["id"]}"}
              class="mt-3"
              role="region"
              aria-label={"Payload of task #{j["name"]}"}
            >
              <%!-- phx-no-format: pre-wrap renders indentation, so the interpolation
                    must stay flush against the tags (the formatter would re-wrap it) --%>
              <div
                class="text-[12px] mono"
                style="white-space:pre-wrap;color:var(--ink-2);background:var(--surface-2);border:1px solid var(--line-3);border-radius:5px;padding:8px 10px;max-height:220px;overflow-y:auto"
                phx-no-format
              >{j["payload"]}</div>
            </div>

            <div
              :if={@history_id == j["id"]}
              id={"task-history-#{j["id"]}"}
              class="mt-3"
              style="border-top:1px solid var(--line-3);padding-top:10px"
              role="region"
              aria-label={"Run history of task #{j["name"]}"}
            >
              <p :if={@runs == []} class="tc-empty">∅ no runs yet</p>
              <div
                :for={r <- @runs}
                class="grid tc-rowgrid text-[11.5px] mono"
                style="grid-template-columns:1.2fr 0.5fr 3fr 0.6fr;gap:10px;padding:4px 0"
              >
                <span class="muted" title={r["fired_at"]}>{ts(r["fired_at"])}</span>
                <span class={run_status_class(r["status"])}>
                  {r["status"]}
                </span>
                <span style="color:var(--ink-2);overflow-wrap:anywhere">{r["detail"]}</span>
                <span class="muted text-right">{r["duration_ms"]}ms</span>
              </div>
            </div>
          </div>

          <form
            :if={@editing_id == j["id"]}
            id={"task-edit-#{j["id"]}"}
            phx-submit="save_edit"
            phx-change="edit_change"
            class="tc-card-pad text-sm"
            style="padding:14px 20px"
          >
            <input type="hidden" name="job[agent]" value={j["agent"]} />
            <input type="hidden" name="job[name]" value={j["name"]} />
            <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
              <div>
                <label class="tc-label" for={"edit-action-#{j["id"]}"}>action</label>
                <select id={"edit-action-#{j["id"]}"} name="job[action]" class="tc-select">
                  <option :for={a <- @actions} value={a["name"]} selected={a["name"] == j["action"]}>
                    {a["name"]} · {a["type"]}
                  </option>
                </select>
              </div>
              <div>
                <label class="tc-label" for={"edit-kind-#{j["id"]}"}>schedule</label>
                <select id={"edit-kind-#{j["id"]}"} name="job[kind]" class="tc-select">
                  <option value="cron" selected={@edit_kind == "cron"}>recurring · cron</option>
                  <option value="once" selected={@edit_kind == "once"}>run once</option>
                </select>
              </div>
              <div>
                <label class="tc-label" for={"edit-tz-#{j["id"]}"}>timezone (IANA)</label>
                <input
                  type="text"
                  id={"edit-tz-#{j["id"]}"}
                  name="job[timezone]"
                  value={j["timezone"]}
                  list="tz-options"
                  autocomplete="off"
                  class="tc-input"
                />
              </div>
            </div>

            <div :if={@edit_kind == "cron"} class="grid grid-cols-2 sm:grid-cols-5 gap-[13px] mb-3">
              <div :for={{field, options, current} <- cron_selects(cron_parts(j["cron_expr"]))}>
                <label class="tc-label" for={"edit-cron-#{field}-#{j["id"]}"}>
                  {cron_field_label(field)}
                </label>
                <select
                  id={"edit-cron-#{field}-#{j["id"]}"}
                  name={"job[cron_#{field}]"}
                  class="tc-select"
                >
                  <option :for={o <- options} value={o} selected={o == current}>
                    {cron_option_label(field, o)}
                  </option>
                </select>
              </div>
            </div>

            <div :if={@edit_kind == "once"} class="mb-3" style="max-width:320px">
              <label class="tc-label" for={"edit-run-at-#{j["id"]}"}>
                run once at (in the task's timezone)
              </label>
              <input
                type="datetime-local"
                id={"edit-run-at-#{j["id"]}"}
                name="job[run_at_local]"
                class="tc-input"
              />
              <p class="faint text-[11px] mt-1">
                leave empty to keep the current schedule{if j["schedule_kind"] == "once",
                  do: " (#{j["run_at"]})"}
              </p>
            </div>

            <label class="tc-label" for={"edit-payload-#{j["id"]}"}>payload / prompt</label>
            <textarea
              id={"edit-payload-#{j["id"]}"}
              name="job[payload]"
              rows="8"
              class="tc-input mb-3"
              style="width:100%"
            >{j["payload"]}</textarea>
            <div class="flex flex-wrap items-center gap-[13px]">
              <button
                id={"task-edit-save-#{j["id"]}"}
                type="submit"
                class="tc-btn tc-btn-primary"
              >
                › save
              </button>
              <button
                id={"task-edit-cancel-#{j["id"]}"}
                type="button"
                class="tc-btn-link"
                phx-click="cancel_edit"
              >
                cancel
              </button>
            </div>
          </form>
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
    </.console_layout>
    """
  end
end
