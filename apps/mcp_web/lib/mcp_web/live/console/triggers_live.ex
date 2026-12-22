defmodule McpWeb.Console.TriggersLive do
  @moduledoc """
  Triggers — the Console face of Mcp.Triggers: cross-context IF-THEN rules
  ("IF a vault document classifies as lab_report THEN wake the agent with ...").
  Cards per trigger with a human-readable rule sentence, enable/disable,
  test-fire, per-trigger fire history, edit-in-place, and a structured create
  and edit form whose topic/field/action choices derive from the code-owned
  catalogs.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components
  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]

  alias McpWeb.Console.{ApprovalComponents, InlineApproval}

  @approval_tools ~w(trigger.create trigger.update trigger.delete trigger.fire_now)
  @inline_approval_tools @approval_tools

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, "triggers:updates")
      Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())
    end

    {:ok,
     socket
     |> assign(
       page_title: "Triggers",
       editing_id: nil,
       history_id: nil,
       fires: [],
       new_topic: nil,
       new_kind: "event",
       new_metric: nil,
       edit_topic: nil,
       new_filter_rows: [0],
       edit_filter_rows: [0],
       owner: Mcp.Auth.Config.owner_username()
     )
     |> InlineApproval.init()
     |> load()}
  end

  defp load(socket) do
    triggers = Mcp.Triggers.list()

    assign(socket,
      triggers: triggers,
      topics: Mcp.Triggers.Topics.all(),
      metrics: Mcp.Triggers.Metrics.all(),
      actions: Mcp.Triggers.available_actions(),
      stats: stats(triggers)
    )
  end

  defp stats(triggers) do
    %{
      total: length(triggers),
      enabled: Enum.count(triggers, & &1["enabled"]),
      fired: Enum.sum(Enum.map(triggers, & &1["fire_count"])),
      failing: Enum.count(triggers, &(&1["last_status"] == "error"))
    }
  end

  @impl true
  def handle_info({:trigger_fired, _id}, socket) do
    socket =
      if socket.assigns.history_id do
        assign(socket, fires: Mcp.Triggers.history(socket.assigns.history_id, 20))
      else
        socket
      end

    {:noreply, load(socket)}
  end

  def handle_info({:resolved, summary}, socket) do
    active_id = socket.assigns.inline_approval && socket.assigns.inline_approval.id
    socket = socket |> InlineApproval.resolved(summary) |> load()

    socket =
      if active_id && active_id == summary[:id] do
        put_flash(socket, :info, trigger_resolution_message(summary[:status]))
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, socket}

  def handle_info({:inline_approval_ready, id}, socket),
    do: {:noreply, InlineApproval.ready(socket, id)}

  def handle_info({:inline_approval_timeout, id, nonce}, socket),
    do: {:noreply, InlineApproval.timeout(socket, id, nonce, @inline_approval_tools)}

  # ── events ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("close_inline_approval", _params, socket) do
    {:noreply, InlineApproval.close(socket)}
  end

  def handle_event("discard_inline_approval", %{"id" => id}, socket) do
    case InlineApproval.discard(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply, put_flash(socket, :info, "Trigger change discarded.")}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "That trigger approval is no longer pending.")}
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
         put_flash(socket, :error, "That trigger approval expired. Stage the change again.")}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "That trigger approval is no longer available.")}
    end
  end

  def handle_event("inline_approval_complete", params, socket) do
    case InlineApproval.complete(socket, params, @inline_approval_tools) do
      {:ok, socket, approval, outcome} ->
        {level, message} =
          ApprovalComponents.success_notice(approval.tool, approval.payload, outcome)

        {:noreply, socket |> load() |> put_flash(level, message)}

      {:retry, socket} ->
        {:noreply, socket}

      {:resolved_elsewhere, socket, status} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, trigger_resolution_message(status))}

      {:terminal_error, socket, :drift} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "The trigger changed after staging. Nothing was applied; review and stage it again."
         )}

      {:terminal_error, socket, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Trigger approval failed — #{InlineApproval.reason_text(reason)}. Nothing was applied."
         )}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @inline_approval_tools)}
  end

  def handle_event("create_change", %{"trigger" => params}, socket) do
    {:noreply,
     assign(socket,
       new_kind: params["kind"] || socket.assigns.new_kind,
       new_topic: params["event_topic"] || socket.assigns.new_topic,
       new_metric: params["metric"] || socket.assigns.new_metric
     )}
  end

  def handle_event("create_change", _params, socket), do: {:noreply, socket}

  # Track the selected topic so the edit form can immediately replace its
  # filter-field choices with the newly selected topic's declared fields.
  # LiveView preserves the other user-edited inputs across this re-render.
  def handle_event("edit_change", %{"trigger" => params}, socket) do
    {:noreply, assign(socket, edit_topic: params["event_topic"] || socket.assigns.edit_topic)}
  end

  def handle_event("edit_change", _params, socket), do: {:noreply, socket}

  # Filter rows are identified by STABLE ids (not positions): removing a middle
  # row must not shuffle the remaining inputs' names, and an emptied list gets
  # a FRESH id so the old row's DOM values cannot resurface.
  def handle_event("add_filter", %{"scope" => scope}, socket) do
    key = filter_rows_key(scope)
    rows = socket.assigns[key]
    {:noreply, assign(socket, key, rows ++ [Enum.max(rows) + 1])}
  end

  def handle_event("remove_filter", %{"scope" => scope, "row" => row}, socket) do
    key = filter_rows_key(scope)
    rows = socket.assigns[key]

    remaining =
      case rows -- [String.to_integer(row)] do
        [] -> [Enum.max(rows) + 1]
        rest -> rest
      end

    {:noreply, assign(socket, key, remaining)}
  end

  def handle_event("create", %{"trigger" => params}, socket) do
    case Mcp.Triggers.prepare_create_effect(trigger_params(params)) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(
           socket,
           "trigger.create",
           effect,
           "Trigger \"#{effect["trigger"]["name"]}\" creation",
           return_focus: "#trigger-create-submit",
           fallback_focus: "#trigger-create-submit"
         )}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    id = String.to_integer(id)
    trigger = Enum.find(socket.assigns.triggers, &(&1["id"] == id))
    rows = max(length((trigger && trigger["filters"]) || []), 1)

    {:noreply,
     assign(socket,
       editing_id: id,
       edit_topic: trigger && trigger["event_topic"],
       edit_filter_rows: Enum.to_list(0..(rows - 1))
     )}
  end

  def handle_event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, editing_id: nil, edit_topic: nil)}

  def handle_event("save_edit", %{"trigger" => params}, socket) do
    id = String.to_integer(params["id"])

    case Mcp.Triggers.prepare_update_effect(id, trigger_params(params)) do
      {:ok, effect} ->
        {:noreply,
         socket
         |> assign(editing_id: nil, edit_topic: nil)
         |> stage_effect(
           "trigger.update",
           effect,
           "Trigger ##{id} update",
           return_focus: "#trigger-edit-button-#{id}",
           fallback_focus: "#trigger-create-submit"
         )}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("toggle", %{"id" => id, "to" => to}, socket) do
    id = String.to_integer(id)

    case Mcp.Triggers.prepare_update_effect(id, %{enabled: to == "on"}) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(
           socket,
           "trigger.update",
           effect,
           "Trigger ##{id} #{if(to == "on", do: "enable", else: "disable")}",
           return_focus: "#trigger-toggle-#{id}",
           fallback_focus: "#trigger-create-submit"
         )}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("fire_now", %{"id" => id}, socket) do
    id = String.to_integer(id)

    case Mcp.Triggers.prepare_fire_now_effect(id) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(
           socket,
           "trigger.fire_now",
           effect,
           "Immediate test fire of trigger ##{id}",
           return_focus: "#trigger-fire-now-#{id}",
           fallback_focus: "#new-trigger-name"
         )}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    id = String.to_integer(id)

    case Mcp.Triggers.prepare_existing_effect(id) do
      {:ok, effect} ->
        {:noreply,
         stage_effect(socket, "trigger.delete", effect, "Trigger ##{id} deletion",
           return_focus: "#trigger-delete-#{id}",
           fallback_focus: "#new-trigger-name"
         )}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("history", %{"id" => id}, socket) do
    id = String.to_integer(id)

    if socket.assigns.history_id == id do
      {:noreply, assign(socket, history_id: nil, fires: [])}
    else
      {:noreply, assign(socket, history_id: id, fires: Mcp.Triggers.history(id, 20))}
    end
  end

  # Form params -> context params. Event filters arrive as dynamic
  # structured rows (field/op/value selects); condition args arrive as one
  # input per declared metric arg (metric_arg_<name>). Blank entries drop.
  defp trigger_params(%{"kind" => "condition"} = params) do
    args =
      params
      |> Enum.filter(fn {k, v} ->
        String.starts_with?(k, "metric_arg_") and String.trim(to_string(v)) != ""
      end)
      |> Map.new(fn {"metric_arg_" <> name, v} -> {name, String.trim(v)} end)

    %{
      name: params["name"],
      kind: "condition",
      metric: params["metric"],
      metric_args: args,
      op: params["op"],
      threshold: params["threshold"],
      poll_interval_minutes: parse_int(params["poll_interval_minutes"], 15),
      refire_after_hours:
        case parse_int(params["refire_after_hours"], 0) do
          0 -> nil
          n -> n
        end,
      action: params["action"],
      payload_template: params["payload_template"],
      cooldown_minutes: parse_int(params["cooldown_minutes"], 0),
      enabled: params["enabled"] != "false"
    }
  end

  defp trigger_params(params) do
    # The rows are dynamic: collect every filter_field_<n> present (numeric
    # order for a stable rule sentence); blank field or value drops the row.
    filters =
      params
      |> Enum.flat_map(fn
        {"filter_field_" <> i, field} when is_binary(field) and field != "" ->
          case Integer.parse(i) do
            {n, ""} -> [{n, field}]
            _ -> []
          end

        _ ->
          []
      end)
      |> Enum.sort()
      |> Enum.flat_map(fn {i, field} ->
        case String.trim(params["filter_value_#{i}"] || "") do
          "" ->
            []

          value ->
            [%{"field" => field, "op" => params["filter_op_#{i}"] || "eq", "value" => value}]
        end
      end)

    %{
      name: params["name"],
      event_topic: params["event_topic"],
      filters: filters,
      action: params["action"],
      payload_template: params["payload_template"],
      once_per_subject: params["once_per_subject"] == "true",
      cooldown_minutes: parse_int(params["cooldown_minutes"], 0),
      enabled: params["enabled"] != "false"
    }
  end

  defp filter_rows_key("edit"), do: :edit_filter_rows
  defp filter_rows_key(_), do: :new_filter_rows

  defp parse_int(v, default) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default

  defp stage_effect(socket, tool, effect, label, opts) do
    open? = ApprovalComponents.inline_approval?(tool, effect)

    {:ok, socket, _row, disposition} =
      InlineApproval.stage(socket, tool, effect, @approval_tools,
        open?: open?,
        return_focus: Keyword.get(opts, :return_focus),
        fallback_focus: Keyword.get(opts, :fallback_focus)
      )

    _ = disposition
    if open?, do: socket, else: put_flash(socket, :info, "#{label} staged in Approvals.")
  end

  defp trigger_resolution_message(status) when status in ["denied", "expired"],
    do: "Trigger approval closed elsewhere. Nothing changed."

  defp trigger_resolution_message(_status),
    do: "Trigger approval resolved elsewhere; trigger state refreshed."

  # ── formatting ──────────────────────────────────────────────────────────────

  defp rule_sentence(%{"kind" => "condition"} = t) do
    args =
      case t["metric_args"] do
        args when is_map(args) and map_size(args) > 0 ->
          "(" <> Enum.map_join(args, ", ", fn {k, v} -> "#{k}=#{v}" end) <> ")"

        _ ->
          ""
      end

    "IF #{t["metric"]}#{args} #{t["op"]} #{t["threshold"]} THEN #{t["action"]} · " <>
      "poll #{t["poll_interval_minutes"]}m"
  end

  defp rule_sentence(t) do
    filters =
      case t["filters"] do
        [] -> ""
        fs -> " AND " <> Enum.map_join(fs, " AND ", &"#{&1["field"]} #{&1["op"]} #{&1["value"]}")
      end

    "IF #{t["event_topic"]}#{filters} THEN #{t["action"]}"
  end

  defp metric_def(metrics, name), do: Enum.find(metrics, &(&1["metric"] == name))

  defp fields_for(topics, topic) do
    case Enum.find(topics, &(&1["topic"] == topic)) do
      nil -> []
      t -> t["fields"]
    end
  end

  # SQLite datetime → relative string; parse hoisted to Console.Components (triggers
  # render an absent last-fired time as "never").
  defp ts(s), do: rel_time_sqlite(s, "never")

  # ── render ──────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:triggers} path="~/triggers" flash={@flash}>
      <.prompt path="~/triggers" cmd="triggers ls --rules" />

      <.cmd_note>
        a trigger is an IF-THEN rule over domain events: IF an event matches its filters THEN
        one allowlisted action fires — "prompt" wakes the external agent with the rendered
        template, "notify" pushes to the owner · templates interpolate only the topic's
        declared fields (never document content) · history keeps the last 100 fires
      </.cmd_note>

      <div class="tc-statgrid grid grid-cols-2 sm:grid-cols-4 mb-6">
        <.stat label="TRIGGERS" value={to_string(@stats.total)} sub="rules defined" />
        <.stat
          label="ENABLED"
          value={to_string(@stats.enabled)}
          sub="armed"
          tone={if(@stats.enabled > 0, do: "green")}
        />
        <.stat label="FIRES" value={to_string(@stats.fired)} sub="all time" />
        <.stat
          label="FAILING"
          value={to_string(@stats.failing)}
          sub="last fire errored"
          tone={if(@stats.failing > 0, do: "red")}
        />
      </div>

      <.section_title>› create_trigger</.section_title>
      <form
        id="trigger-create"
        phx-submit="create"
        phx-change="create_change"
        class="tc-card-strong tc-card-pad text-sm mb-7"
      >
        <p class="muted text-[12px] mb-4">
          # an EVENT rule reacts when something happens (pick a topic + AND-ed filters — add as
          many as needed); a CONDITION rule polls a metric and fires on the edge when the
          comparison becomes true (re-arming when it goes false) · {"{{field}}"} interpolates
          the declared fields · "prompt" wakes the external agent with the rendered text
        </p>
        <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
          <div>
            <label class="tc-label" for="new-trigger-name">name</label>
            <input
              type="text"
              id="new-trigger-name"
              name="trigger[name]"
              placeholder="lab-report-to-health"
              class="tc-input"
              required
            />
          </div>
          <div>
            <label class="tc-label" for="new-trigger-kind">rule kind</label>
            <select id="new-trigger-kind" name="trigger[kind]" class="tc-select">
              <option value="event" selected={@new_kind == "event"}>event · when X happens</option>
              <option value="condition" selected={@new_kind == "condition"}>
                condition · while X compares true
              </option>
            </select>
          </div>
          <div>
            <label class="tc-label" for="new-trigger-action">then (action)</label>
            <select id="new-trigger-action" name="trigger[action]" class="tc-select">
              <option :for={a <- @actions} value={a["name"]} selected={a["name"] == "prompt"}>
                {a["name"]} · {a["type"]}
              </option>
            </select>
          </div>
        </div>

        <div :if={@new_kind == "event"} class="mb-3" style="max-width:420px">
          <label class="tc-label" for="new-trigger-topic">when (event topic)</label>
          <select id="new-trigger-topic" name="trigger[event_topic]" class="tc-select">
            <option :for={t <- @topics} value={t["topic"]} selected={t["topic"] == @new_topic}>
              {t["topic"]}
            </option>
          </select>
        </div>

        <div :if={@new_kind == "event"} class="mb-3">
          <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px]">
            <div
              :for={{i, idx} <- Enum.with_index(@new_filter_rows)}
              class="flex flex-wrap items-end gap-[6px]"
            >
              <div style="flex:1;min-width:90px">
                <label class="tc-label" for={"new-ff-#{i}"}>filter {idx + 1}</label>
                <select id={"new-ff-#{i}"} name={"trigger[filter_field_#{i}]"} class="tc-select">
                  <option value="">— none —</option>
                  <option
                    :for={f <- fields_for(@topics, @new_topic || hd(@topics)["topic"])}
                    value={f}
                  >
                    {f}
                  </option>
                </select>
              </div>
              <div style="min-width:88px">
                <label class="sr-only" for={"new-fo-#{i}"}>filter {idx + 1} operator</label>
                <select id={"new-fo-#{i}"} name={"trigger[filter_op_#{i}]"} class="tc-select">
                  <option :for={op <- Mcp.Triggers.filter_ops()} value={op}>{op}</option>
                </select>
              </div>
              <div style="flex:1;min-width:90px">
                <label class="sr-only" for={"new-fv-#{i}"}>filter {idx + 1} value</label>
                <input
                  type="text"
                  id={"new-fv-#{i}"}
                  name={"trigger[filter_value_#{i}]"}
                  placeholder="value"
                  class="tc-input"
                />
              </div>
              <button
                :if={length(@new_filter_rows) > 1}
                type="button"
                class="tc-btn-link"
                style="padding-bottom:7px"
                phx-click="remove_filter"
                phx-value-scope="new"
                phx-value-row={i}
                aria-label={"Remove filter #{idx + 1}"}
              >
                ×
              </button>
            </div>
          </div>
          <button
            :if={length(@new_filter_rows) < 8}
            type="button"
            class="tc-btn-link mt-2"
            phx-click="add_filter"
            phx-value-scope="new"
          >
            + add filter
          </button>
        </div>

        <div :if={@new_kind == "condition"} class="grid grid-cols-2 sm:grid-cols-4 gap-[13px] mb-3">
          <div>
            <label class="tc-label" for="new-trigger-metric">metric</label>
            <select id="new-trigger-metric" name="trigger[metric]" class="tc-select">
              <option
                :for={m <- @metrics}
                value={m["metric"]}
                selected={m["metric"] == (@new_metric || hd(@metrics)["metric"])}
              >
                {m["metric"]} · {m["cost"]}
              </option>
            </select>
          </div>
          <div :for={
            arg <- (metric_def(@metrics, @new_metric || hd(@metrics)["metric"]) || %{})["args"] || []
          }>
            <label class="tc-label" for={"new-arg-#{arg["name"]}"}>{arg["name"]}</label>
            <input
              type="text"
              id={"new-arg-#{arg["name"]}"}
              name={"trigger[metric_arg_#{arg["name"]}]"}
              placeholder={arg["description"]}
              class="tc-input"
            />
          </div>
          <div>
            <label class="tc-label" for="new-trigger-op">comparator</label>
            <select id="new-trigger-op" name="trigger[op]" class="tc-select">
              <option :for={op <- Mcp.Triggers.condition_ops()} value={op} selected={op == "lte"}>
                {op}
              </option>
            </select>
          </div>
          <div>
            <label class="tc-label" for="new-trigger-threshold">threshold</label>
            <input
              type="text"
              id="new-trigger-threshold"
              name="trigger[threshold]"
              placeholder="500"
              class="tc-input"
            />
          </div>
          <div>
            <label class="tc-label" for="new-trigger-poll">poll (minutes)</label>
            <input
              type="number"
              min="1"
              max="1440"
              id="new-trigger-poll"
              name="trigger[poll_interval_minutes]"
              value="15"
              class="tc-input"
            />
          </div>
          <div>
            <label class="tc-label" for="new-trigger-refire">re-nag hours (0 = edge only)</label>
            <input
              type="number"
              min="0"
              id="new-trigger-refire"
              name="trigger[refire_after_hours]"
              value="0"
              class="tc-input"
            />
          </div>
        </div>

        <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
          <label
            :if={@new_kind == "event"}
            class="tc-checkline"
            style="font-size:12px;align-self:end"
          >
            <input type="hidden" name="trigger[once_per_subject]" value="false" />
            <input
              type="checkbox"
              name="trigger[once_per_subject]"
              value="true"
              checked
              class="tc-check"
            /> fire at most once per subject
          </label>
          <div>
            <label class="tc-label" for="new-trigger-cooldown">cooldown (minutes, 0 = none)</label>
            <input
              type="number"
              min="0"
              id="new-trigger-cooldown"
              name="trigger[cooldown_minutes]"
              value="0"
              class="tc-input"
            />
          </div>
        </div>

        <label class="tc-label" for="new-trigger-template">payload template</label>
        <textarea
          id="new-trigger-template"
          name="trigger[payload_template]"
          rows="7"
          class="tc-input mb-3"
          style="width:100%"
          placeholder={"A new lab report was filed: \"{{title}}\" (vault document {{id}}). Read it with vault_get_document and ..."}
        ></textarea>
        <div class="flex flex-wrap items-center gap-[13px]">
          <button id="trigger-create-submit" type="submit" class="tc-btn tc-btn-primary">
            › create
          </button>
        </div>
      </form>

      <.section_title>
        rules
        <span class="dim">// {length(@triggers)} {pluralize(length(@triggers), "trigger")}</span>
      </.section_title>

      <p :if={@triggers == []} class="tc-empty mb-7">
        ∅ no triggers yet — create one above
      </p>

      <div class="flex flex-col gap-3 mb-7">
        <div
          :for={t <- @triggers}
          class="tc-card"
          id={"trigger-#{t["id"]}"}
          style={if(!t["enabled"], do: "opacity:.68")}
        >
          <div
            class="flex flex-wrap items-center gap-x-[9px] gap-y-1"
            style="padding:12px 20px;background:var(--row);border-bottom:1.5px solid var(--line)"
          >
            <span class="text-[14px] font-extrabold green">{t["name"]}</span>
            <span class={["tc-pill", if(t["enabled"], do: "tc-pill-ok", else: "tc-pill-off")]}>
              {if t["enabled"], do: "enabled", else: "disabled"}
            </span>
            <span
              :if={t["kind"] == "condition"}
              class={[
                "tc-pill",
                if(t["state"] == "firing", do: "tc-pill-err", else: "tc-pill-ok")
              ]}
            >
              {if t["state"] == "firing", do: "firing", else: "armed"}
            </span>
            <span :if={t["kind"] == "condition" and t["last_value"]} class="text-[11.5px] muted">
              last value {t["last_value"]}
            </span>
            <span class="text-[11.5px] muted" title={t["last_fired_at"]}>
              last fired {ts(t["last_fired_at"])} · {t["fire_count"]} fires
            </span>
            <span style="flex:1"></span>
            <span class="text-[11.5px] mono muted">#{t["id"]}</span>
          </div>

          <div :if={@editing_id != t["id"]} class="tc-card-pad" style="padding:14px 20px">
            <div class="text-[12.5px] mono mb-3" style="overflow-wrap:anywhere">
              {rule_sentence(t)}
            </div>

            <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
              <div>
                <div class="tc-label">dedup / cooldown</div>
                <div class="text-[12.5px]">
                  {if t["once_per_subject"], do: "once per subject", else: "every match"} · {t[
                    "cooldown_minutes"
                  ]}m cooldown
                </div>
              </div>
              <div>
                <div class="tc-label">last outcome</div>
                <div class="text-[12.5px]">
                  <span class={run_status_class(t["last_status"])}>
                    {t["last_status"] || "never fired"}
                  </span>
                </div>
              </div>
              <div>
                <div class="tc-label">action</div>
                <div class="text-[12.5px] mono">{t["action"]}</div>
              </div>
            </div>

            <div class="mb-3">
              <div class="tc-label">payload template</div>
              <%!-- phx-no-format: pre-wrap renders indentation, keep interpolation flush --%>
              <div
                class="text-[12px] mono"
                style="white-space:pre-wrap;color:var(--ink-2);background:var(--surface-2);border:1px solid var(--line-3);border-radius:5px;padding:8px 10px;max-height:180px;overflow-y:auto"
                phx-no-format
              >{t["payload_template"]}</div>
            </div>

            <div
              :if={t["last_status"] == "error" and t["last_detail"] not in [nil, ""]}
              class="text-[11.5px] mono mb-3"
              style="color:var(--red)"
              role="alert"
            >
              ! {t["last_detail"]}
            </div>

            <div class="flex flex-wrap items-center gap-[13px]">
              <button
                id={"trigger-fire-now-#{t["id"]}"}
                class="tc-btn-link"
                phx-click="fire_now"
                phx-value-id={t["id"]}
                data-confirm={"Test-fire \"#{t["name"]}\"? The action runs for real (a prompt trigger wakes the agent)."}
                aria-label={"Test-fire trigger #{t["name"]}"}
              >
                test fire
              </button>
              <button
                id={"trigger-edit-button-#{t["id"]}"}
                class="tc-btn-link"
                phx-click="edit"
                phx-value-id={t["id"]}
                aria-label={"Edit trigger #{t["name"]}"}
              >
                edit
              </button>
              <button
                id={"trigger-history-button-#{t["id"]}"}
                class="tc-btn-link"
                phx-click="history"
                phx-value-id={t["id"]}
                aria-expanded={to_string(@history_id == t["id"])}
                aria-controls={"trigger-history-#{t["id"]}"}
                aria-label={"Fire history of trigger #{t["name"]}"}
              >
                {if @history_id == t["id"], do: "hide history", else: "history"}
              </button>
              <button
                id={"trigger-toggle-#{t["id"]}"}
                class="tc-btn-link"
                phx-click="toggle"
                phx-value-id={t["id"]}
                phx-value-to={if t["enabled"], do: "off", else: "on"}
                aria-label={"#{if t["enabled"], do: "Disable", else: "Enable"} trigger #{t["name"]}"}
              >
                {if t["enabled"], do: "disable", else: "enable"}
              </button>
              <button
                id={"trigger-delete-#{t["id"]}"}
                class="tc-btn-link tc-btn-link-danger"
                phx-click="delete"
                phx-value-id={t["id"]}
                data-confirm={"Delete trigger \"#{t["name"]}\" and its history?"}
                aria-label={"Delete trigger #{t["name"]}"}
              >
                delete
              </button>
            </div>

            <div
              :if={@history_id == t["id"]}
              id={"trigger-history-#{t["id"]}"}
              class="mt-3"
              style="border-top:1px solid var(--line-3);padding-top:10px"
              role="region"
              aria-label={"Fire history of trigger #{t["name"]}"}
            >
              <p :if={@fires == []} class="tc-empty">∅ no fires yet</p>
              <div
                :for={f <- @fires}
                class="grid tc-rowgrid text-[11.5px] mono"
                style="grid-template-columns:1.2fr 0.5fr 3fr 0.6fr;gap:10px;padding:4px 0"
              >
                <span class="muted" title={f["fired_at"]}>
                  {ts(f["fired_at"])}{if f["test"], do: " · test"}
                </span>
                <span class={run_status_class(f["status"])}>
                  {f["status"]}
                </span>
                <span style="color:var(--ink-2);overflow-wrap:anywhere">{f["detail"]}</span>
                <span class="muted text-right">{f["duration_ms"]}ms</span>
              </div>
            </div>
          </div>

          <form
            :if={@editing_id == t["id"]}
            id={"trigger-edit-#{t["id"]}"}
            phx-submit="save_edit"
            phx-change="edit_change"
            class="tc-card-pad text-sm"
            style="padding:14px 20px"
          >
            <input type="hidden" name="trigger[id]" value={t["id"]} />
            <input type="hidden" name="trigger[kind]" value={t["kind"]} />
            <input type="hidden" name="trigger[metric]" value={t["metric"]} />
            <input type="hidden" name="trigger[enabled]" value={to_string(t["enabled"])} />

            <div
              :if={t["kind"] == "condition"}
              class="grid grid-cols-2 sm:grid-cols-5 gap-[13px] mb-3"
            >
              <div :for={arg <- (metric_def(@metrics, t["metric"]) || %{})["args"] || []}>
                <label class="tc-label" for={"edit-arg-#{arg["name"]}-#{t["id"]}"}>
                  {arg["name"]}
                </label>
                <input
                  type="text"
                  id={"edit-arg-#{arg["name"]}-#{t["id"]}"}
                  name={"trigger[metric_arg_#{arg["name"]}]"}
                  value={(t["metric_args"] || %{})[arg["name"]]}
                  class="tc-input"
                />
              </div>
              <div>
                <label class="tc-label" for={"edit-op-#{t["id"]}"}>comparator</label>
                <select id={"edit-op-#{t["id"]}"} name="trigger[op]" class="tc-select">
                  <option
                    :for={op <- Mcp.Triggers.condition_ops()}
                    value={op}
                    selected={op == t["op"]}
                  >
                    {op}
                  </option>
                </select>
              </div>
              <div>
                <label class="tc-label" for={"edit-threshold-#{t["id"]}"}>threshold</label>
                <input
                  type="text"
                  id={"edit-threshold-#{t["id"]}"}
                  name="trigger[threshold]"
                  value={t["threshold"]}
                  class="tc-input"
                  required
                />
              </div>
              <div>
                <label class="tc-label" for={"edit-poll-#{t["id"]}"}>poll (minutes)</label>
                <input
                  type="number"
                  min="1"
                  max="1440"
                  id={"edit-poll-#{t["id"]}"}
                  name="trigger[poll_interval_minutes]"
                  value={t["poll_interval_minutes"]}
                  class="tc-input"
                />
              </div>
              <div>
                <label class="tc-label" for={"edit-refire-#{t["id"]}"}>
                  re-nag hours (0 = edge only)
                </label>
                <input
                  type="number"
                  min="0"
                  id={"edit-refire-#{t["id"]}"}
                  name="trigger[refire_after_hours]"
                  value={t["refire_after_hours"] || 0}
                  class="tc-input"
                />
              </div>
            </div>
            <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
              <div>
                <label class="tc-label" for={"edit-name-#{t["id"]}"}>name</label>
                <input
                  type="text"
                  id={"edit-name-#{t["id"]}"}
                  name="trigger[name]"
                  value={t["name"]}
                  class="tc-input"
                  required
                />
              </div>
              <div>
                <label class="tc-label" for={"edit-action-#{t["id"]}"}>action</label>
                <select id={"edit-action-#{t["id"]}"} name="trigger[action]" class="tc-select">
                  <option :for={a <- @actions} value={a["name"]} selected={a["name"] == t["action"]}>
                    {a["name"]} · {a["type"]}
                  </option>
                </select>
              </div>
              <div>
                <label class="tc-label" for={"edit-cooldown-#{t["id"]}"}>cooldown (minutes)</label>
                <input
                  type="number"
                  min="0"
                  id={"edit-cooldown-#{t["id"]}"}
                  name="trigger[cooldown_minutes]"
                  value={t["cooldown_minutes"]}
                  class="tc-input"
                />
              </div>
            </div>

            <div :if={t["kind"] == "event"} class="mb-3" style="max-width:420px">
              <label class="tc-label" for={"edit-topic-#{t["id"]}"}>when (event topic)</label>
              <select
                id={"edit-topic-#{t["id"]}"}
                name="trigger[event_topic]"
                class="tc-select"
              >
                <option
                  :for={topic <- @topics}
                  value={topic["topic"]}
                  selected={topic["topic"] == @edit_topic}
                >
                  {topic["topic"]}
                </option>
              </select>
            </div>

            <div :if={t["kind"] != "condition"} class="mb-3">
              <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px]">
                <div
                  :for={{i, idx} <- Enum.with_index(@edit_filter_rows)}
                  class="flex flex-wrap items-end gap-[6px]"
                >
                  <div style="flex:1;min-width:90px">
                    <label class="tc-label" for={"edit-ff-#{i}-#{t["id"]}"}>filter {idx + 1}</label>
                    <select
                      id={"edit-ff-#{i}-#{t["id"]}"}
                      name={"trigger[filter_field_#{i}]"}
                      class="tc-select"
                    >
                      <option value="">— none —</option>
                      <option
                        :for={f <- fields_for(@topics, @edit_topic || t["event_topic"])}
                        value={f}
                        selected={f == get_in(Enum.at(t["filters"], i) || %{}, ["field"])}
                      >
                        {f}
                      </option>
                    </select>
                  </div>
                  <div style="min-width:88px">
                    <label class="sr-only" for={"edit-fo-#{i}-#{t["id"]}"}>
                      filter {idx + 1} operator
                    </label>
                    <select
                      id={"edit-fo-#{i}-#{t["id"]}"}
                      name={"trigger[filter_op_#{i}]"}
                      class="tc-select"
                    >
                      <option
                        :for={op <- Mcp.Triggers.filter_ops()}
                        value={op}
                        selected={op == get_in(Enum.at(t["filters"], i) || %{}, ["op"])}
                      >
                        {op}
                      </option>
                    </select>
                  </div>
                  <div style="flex:1;min-width:90px">
                    <label class="sr-only" for={"edit-fv-#{i}-#{t["id"]}"}>
                      filter {idx + 1} value
                    </label>
                    <input
                      type="text"
                      id={"edit-fv-#{i}-#{t["id"]}"}
                      name={"trigger[filter_value_#{i}]"}
                      value={get_in(Enum.at(t["filters"], i) || %{}, ["value"])}
                      class="tc-input"
                    />
                  </div>
                  <button
                    type="button"
                    class="tc-btn-link"
                    style="padding-bottom:7px"
                    phx-click="remove_filter"
                    phx-value-scope="edit"
                    phx-value-row={i}
                    aria-label={"Remove filter #{idx + 1}"}
                  >
                    ×
                  </button>
                </div>
              </div>
              <button
                :if={length(@edit_filter_rows) < 8}
                type="button"
                class="tc-btn-link mt-2"
                phx-click="add_filter"
                phx-value-scope="edit"
              >
                + add filter
              </button>
            </div>

            <label :if={t["kind"] != "condition"} class="tc-checkline mb-3" style="font-size:12px">
              <input type="hidden" name="trigger[once_per_subject]" value="false" />
              <input
                type="checkbox"
                name="trigger[once_per_subject]"
                value="true"
                checked={t["once_per_subject"]}
                class="tc-check"
              /> fire at most once per subject
            </label>

            <label class="tc-label" for={"edit-template-#{t["id"]}"}>payload template</label>
            <textarea
              id={"edit-template-#{t["id"]}"}
              name="trigger[payload_template]"
              rows="7"
              class="tc-input mb-3"
              style="width:100%"
            >{t["payload_template"]}</textarea>
            <div class="flex flex-wrap items-center gap-[13px]">
              <button
                id={"trigger-save-#{t["id"]}"}
                type="submit"
                class="tc-btn tc-btn-primary"
              >
                › save
              </button>
              <button
                id={"trigger-cancel-edit-#{t["id"]}"}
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
