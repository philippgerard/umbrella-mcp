defmodule McpWeb.Console.PersonasLive do
  @moduledoc """
  Owner-facing Console overview of the current simulated state for every known
  project agent. Loading the overview may materialize a missing daily snapshot.

  Persona materialization and agent discovery stay in the Persona context. A
  separate bounded Request Log read adds server-side context-response receipts
  without treating them as proof of conversation timing, transport delivery, or
  model application. This
  LiveView only projects those read models into operator-facing cards.
  """
  use McpWeb, :live_view

  import McpWeb.Console.Components

  @refresh_ms 60_000
  @axes ~w(valence energy focus patience warmth mischief)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: schedule_refresh()

    {:ok,
     socket
     |> assign(page_title: "Personas", load_error: nil, axes: @axes)
     |> stream_configure(:personas, dom_id: &persona_dom_id/1)
     |> load()}
  end

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, load(socket)}
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_ms)

  defp load(socket) do
    case Mcp.Persona.list_current_agents([]) do
      {:ok, overview} when is_map(overview) ->
        agents = normalize_agents(overview["agents"])
        {response_status, receipts} = persona_context_receipts(agents)
        agents = attach_response_receipts(agents, response_status, receipts)

        socket
        |> assign(
          load_error: nil,
          overview: normalize_overview(overview, agents),
          persona_count: length(agents)
        )
        |> stream(:personas, agents, reset: true)

      {:error, _message} ->
        load_failed(socket)
    end
  rescue
    _error -> load_failed(socket)
  end

  defp load_failed(socket) do
    socket
    |> assign(
      load_error: "Current Persona states are unavailable.",
      overview: empty_overview(),
      persona_count: 0
    )
    |> stream(:personas, [], reset: true)
  end

  defp normalize_agents(agents) when is_list(agents) do
    agents
    |> Enum.filter(&is_map/1)
    |> Enum.map(&normalize_agent_entry/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_agents(_agents), do: []

  defp persona_context_receipts(agents) do
    agent_ids = Enum.map(agents, & &1["agent"])
    {:available, Mcp.RequestLog.latest_persona_context_responses(agent_ids)}
  rescue
    _error -> {:unavailable, %{}}
  end

  defp attach_response_receipts(agents, status, receipts) do
    Enum.map(agents, fn entry ->
      entry
      |> Map.put("response_history", status)
      |> Map.put("response_receipt", receipts[entry["agent"]])
    end)
  end

  defp normalize_agent_entry(%{"agent" => agent} = entry)
       when is_binary(agent) and agent != "" do
    cond do
      is_map(entry["persona"]) ->
        entry
        |> Map.put_new("status", "ready")
        |> Map.put_new("catalog_profile", false)

      is_map(entry["daily"]) ->
        %{
          "agent" => agent,
          "catalog_profile" => false,
          "status" => entry["status"] || "ready",
          "persona" => entry
        }

      true ->
        entry
        |> Map.put_new("status", "unavailable")
        |> Map.put_new("catalog_profile", false)
    end
  end

  defp normalize_agent_entry(_entry), do: nil

  defp normalize_overview(overview, agents) do
    ready = Enum.count(agents, &ready?/1)
    unavailable = length(agents) - ready

    schema_counts =
      agents
      |> Enum.filter(&ready?/1)
      |> Enum.frequencies_by(&schema_version/1)

    %{
      date: text(overview["date"]),
      timezone: text(overview["timezone"]),
      as_of: text(overview["as_of"]),
      returned: integer(overview["returned"], length(agents)),
      total: integer(overview["total"], length(agents)),
      limit: integer(overview["limit"], length(agents)),
      omitted: integer(overview["omitted"], 0),
      truncated: overview["truncated"] == true,
      ready: ready,
      unavailable: unavailable,
      v1: Map.get(schema_counts, 1, 0),
      v2: Map.get(schema_counts, 2, 0)
    }
  end

  defp empty_overview do
    %{
      date: "—",
      timezone: "—",
      as_of: "—",
      returned: 0,
      total: 0,
      limit: 0,
      omitted: 0,
      truncated: false,
      ready: 0,
      unavailable: 0,
      v1: 0,
      v2: 0
    }
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:personas} path="~/personas" flash={@flash}>
      <.prompt path="~/personas" cmd="persona list --today" />

      <div class="flex flex-wrap items-start justify-between gap-3 mb-5">
        <.cmd_note>
          simulated local-day states · one boundary per project-agent slug, never per OAuth token
          · opening or refreshing materializes a missing daily snapshot once · no edit controls ·
          refreshes every 60s
        </.cmd_note>
        <button
          id="personas-refresh"
          type="button"
          class="tc-btn tc-btn-primary"
          phx-click="refresh"
        >
          refresh
        </button>
      </div>

      <div id="personas-stats" class="tc-statgrid grid grid-cols-2 xl:grid-cols-4 mb-6">
        <.stat
          label="KNOWN_AGENTS"
          value={to_string(@overview.total)}
          sub={known_sub(@overview)}
          tone={if(@overview.unavailable > 0, do: "amber")}
          size="sm"
        />
        <.stat
          label="SHOWN"
          value={to_string(@overview.returned)}
          sub={"#{@overview.ready} ready · #{@overview.unavailable} unavailable"}
          tone={if(@overview.truncated, do: "amber")}
          size="sm"
        />
        <.stat
          label="LOCAL_DAY"
          value={@overview.date}
          sub={@overview.timezone}
          size="sm"
        />
        <.stat
          label="SCHEMA"
          value={schema_value(@overview)}
          sub={schema_sub(@overview)}
          tone={if(@overview.unavailable > 0, do: "amber")}
          size="sm"
        />
      </div>

      <div
        :if={@overview.as_of != "—"}
        id="personas-as-of"
        class="tc-persona-as-of"
      >
        snapshot {@overview.as_of}
      </div>

      <p id="personas-response-boundary" class="tc-note">
        # Server-side audit evidence only. A retained context response means mcp.get_context
        produced a Persona-bearing result. It may come from another client or a late/manual
        call; it does not establish conversation bootstrap and does not prove transport receipt
        or model use. Missing history is not proof that no context response was produced.
      </p>

      <div :if={@load_error} id="personas-error" class="tc-empty" role="alert">
        {@load_error}
      </div>

      <div :if={!@load_error and @persona_count == 0} id="personas-empty" class="tc-empty">
        ∅ no Persona agents are known yet
      </div>

      <.section_title :if={!@load_error and @persona_count > 0}>
        current states
        <span class="dim">// {@persona_count} {pluralize(@persona_count, "agent")}</span>
      </.section_title>

      <div
        id="personas-list"
        class="tc-persona-list"
        role="list"
        phx-update="stream"
      >
        <article
          :for={{dom_id, entry} <- @streams.personas}
          id={dom_id}
          class="tc-card tc-persona-card"
          role="listitem"
          aria-labelledby={"persona-title-#{entry["agent"]}"}
          data-agent={entry["agent"]}
          data-status={entry["status"]}
          data-schema-version={schema_version(entry)}
        >
          <header class="tc-persona-head">
            <div class="tc-persona-identity">
              <span class="tc-persona-agent">{entry["agent"]}/</span>
              <h2 id={"persona-title-#{entry["agent"]}"} class="tc-persona-name">
                {display_name(entry)}
              </h2>
              <span :if={role(entry) != "—"} class="tc-persona-role">{role(entry)}</span>
            </div>
            <div class="tc-persona-badges" aria-label="Persona metadata">
              <span :if={entry["catalog_profile"] == true} class="tc-persona-badge">catalog</span>
              <span :if={ready?(entry)} class="tc-persona-badge">
                v{schema_version(entry)}
              </span>
              <span :if={!ready?(entry)} class="tc-pill tc-pill-err">unavailable</span>
            </div>
          </header>

          <section
            id={"persona-response-#{entry["agent"]}"}
            class="tc-persona-section"
            aria-label="Retained Persona context response"
            data-status={response_status(entry)}
            data-tool={response_receipt_value(entry, "tool")}
            data-at={response_receipt_value(entry, "at")}
          >
            <h3 class="tc-persona-section-title">last retained Persona context response</h3>
            <dl :if={response_status(entry) == "retained"} class="tc-persona-fact-grid">
              <.persona_fact label="status">retained context response</.persona_fact>
              <.persona_fact label="recorded at">
                <time datetime={response_time_iso(entry)}>{response_time_label(entry)}</time>
              </.persona_fact>
              <.persona_fact label="tool">{response_tool_label(entry)}</.persona_fact>
            </dl>
            <dl :if={response_status(entry) == "not-retained"} class="tc-persona-fact-grid">
              <.persona_fact label="status">no Persona-bearing context response</.persona_fact>
              <.persona_fact label="audit window">
                rolling 30 days · newest 2,000 calls
              </.persona_fact>
            </dl>
            <dl :if={response_status(entry) == "history-unavailable"} class="tc-persona-fact-grid">
              <.persona_fact label="status">request history unavailable</.persona_fact>
              <.persona_fact label="Persona">current state is still shown</.persona_fact>
            </dl>
          </section>

          <div :if={!ready?(entry)} class="tc-persona-unavailable">
            <p>{unavailable_reason(entry)}</p>
          </div>

          <div :if={ready?(entry)} class="tc-persona-body">
            <section
              :if={response_habits(entry) != []}
              id={"persona-session-style-#{entry["agent"]}"}
              class="tc-persona-session-style"
              aria-labelledby={"persona-session-style-title-#{entry["agent"]}"}
              data-schema-version={session_style_schema_version(entry)}
              data-expression-strength={expression_strength(entry)}
              data-expression-cap={expression_cap(entry)}
            >
              <div class="tc-persona-session-style-head">
                <div>
                  <h3 id={"persona-session-style-title-#{entry["agent"]}"}>
                    intended session style
                  </h3>
                  <p>
                    all four habits apply unless user or safety context overrides · cap scales
                    intensity and flourish · not proof of application
                  </p>
                </div>
                <span :if={expression_summary(entry)} class="tc-persona-expression">
                  {expression_summary(entry)}
                </span>
              </div>

              <ol
                id={"persona-response-habits-#{entry["agent"]}"}
                class="tc-persona-response-habits"
              >
                <li
                  :for={{habit, index} <- Enum.with_index(response_habits(entry), 1)}
                  data-habit-index={index}
                >
                  <span aria-hidden="true">{habit_number(index)}</span>
                  <p>{habit}</p>
                </li>
              </ol>
            </section>

            <section class="tc-persona-intro" aria-label="Daily realization">
              <p
                id={"persona-headline-#{entry["agent"]}"}
                class="tc-persona-headline"
              >
                {daily(entry)["headline"] || "No headline available."}
              </p>
              <p class="tc-persona-report">
                {daily(entry)["self_report"] || "No self-report available."}
              </p>
            </section>

            <section class="tc-persona-section" aria-label="Mood and facets">
              <h3 class="tc-persona-section-title">mood & facets</h3>

              <dl
                :if={facets(entry) != []}
                id={"persona-facets-#{entry["agent"]}"}
                class="tc-persona-facets"
              >
                <div
                  :for={facet <- facets(entry)}
                  class="tc-persona-facet"
                  data-category={facet["category"]}
                >
                  <dt>{facet["category"] || "facet"}</dt>
                  <dd>
                    <span>{facet["label"] || humanize(facet["code"])}</span>
                    <p :if={facet["description"]}>{facet["description"]}</p>
                  </dd>
                </div>
              </dl>

              <div
                :if={facets(entry) == []}
                id={"persona-facets-#{entry["agent"]}"}
                class="tc-persona-legacy"
                data-category="archetype"
              >
                <span>daily archetype</span>
                <strong>{humanize(daily(entry)["archetype"])}</strong>
                <small>V1 state — factorized facets are not stored for this day</small>
              </div>
            </section>

            <section class="tc-persona-section" aria-label="Current phase and episode">
              <h3 class="tc-persona-section-title">right now</h3>
              <div class="tc-persona-now-grid">
                <div id={"persona-phase-#{entry["agent"]}"} class="tc-persona-now">
                  <span>phase</span>
                  <strong>{phase(entry)["label"] || humanize(phase(entry)["code"])}</strong>
                  <p>{phase(entry)["description"] || "No phase description."}</p>
                  <small>{phase_window(entry)}</small>
                </div>
                <div id={"persona-episode-#{entry["agent"]}"} class="tc-persona-now">
                  <span>episode</span>
                  <strong>{episode_label(entry)}</strong>
                  <p>{episode_description(entry)}</p>
                  <small>{episode_progress(entry)}</small>
                </div>
              </div>
            </section>

            <section class="tc-persona-section" aria-label="Active overlays">
              <h3 class="tc-persona-section-title">active overlays</h3>
              <div class="tc-persona-overlay-grid">
                <div id={"persona-rituals-#{entry["agent"]}"} class="tc-persona-overlay">
                  <span>rituals</span>
                  <ul :if={rituals(entry) != []}>
                    <li :for={ritual <- rituals(entry)}>
                      <strong>{ritual["label"] || humanize(ritual["code"])}</strong>
                      <small>{ritual["description"]}</small>
                    </li>
                  </ul>
                  <p :if={rituals(entry) == []}>none active</p>
                </div>
                <div id={"persona-signals-#{entry["agent"]}"} class="tc-persona-overlay">
                  <span>signals</span>
                  <ul :if={signals(entry) != []}>
                    <li :for={signal <- signals(entry)}>
                      <strong>{signal["label"] || humanize(signal["code"])}</strong>
                      <small>{signal["description"]}</small>
                    </li>
                  </ul>
                  <p :if={signals(entry) == []}>none active</p>
                </div>
              </div>
            </section>

            <section class="tc-persona-section" aria-label="Behavior projection">
              <h3 class="tc-persona-section-title">behavior</h3>
              <dl id={"persona-behavior-#{entry["agent"]}"} class="tc-persona-fact-grid">
                <.persona_fact label="delivery">
                  {behavior_value(entry, ~w(cadence verbosity))}
                </.persona_fact>
                <.persona_fact label="reasoning">
                  {behavior_value(entry, ~w(reasoning_style structure))}
                </.persona_fact>
                <.persona_fact label="social posture">
                  {behavior_value(entry, ~w(social_posture warmth))}
                </.persona_fact>
                <.persona_fact label="directness">
                  {behavior_value(entry, ~w(directness))}
                </.persona_fact>
                <.persona_fact label="humor">
                  {behavior_value(entry, ~w(humor_style))}
                </.persona_fact>
                <.persona_fact label="signature">
                  {behavior_value(entry, ~w(signature_move opening_style))}
                </.persona_fact>
              </dl>
            </section>

            <section class="tc-persona-section" aria-label="Effective axes">
              <h3 class="tc-persona-section-title">effective axes</h3>
              <dl id={"persona-axes-#{entry["agent"]}"} class="tc-persona-axes">
                <div
                  :for={axis <- @axes}
                  class="tc-persona-axis"
                  data-axis={axis}
                >
                  <dt>{axis}</dt>
                  <dd>
                    <span>{axis_value(entry, axis)}</span>
                    <div
                      :if={is_number(axis_number(entry, axis))}
                      class={[
                        "tc-persona-axis-meter",
                        axis == "valence" && "tc-persona-axis-meter-valence"
                      ]}
                      role="meter"
                      aria-label={"#{axis} for #{display_name(entry)}"}
                      aria-valuemin={axis_min(axis)}
                      aria-valuemax="1"
                      aria-valuenow={axis_number(entry, axis)}
                      aria-valuetext={axis_value(entry, axis)}
                    >
                      <span style={"width: #{axis_meter_width(entry, axis)}%"}></span>
                    </div>
                  </dd>
                </div>
              </dl>
            </section>

            <p class="tc-persona-disclosure">
              # {disclosure(entry)}
            </p>
          </div>
        </article>
      </div>
    </.console_layout>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp persona_fact(assigns) do
    ~H"""
    <div class="tc-persona-fact">
      <dt>{@label}</dt>
      <dd>{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  defp normalize_entry_persona(%{"persona" => persona}) when is_map(persona), do: persona
  defp normalize_entry_persona(_entry), do: %{}

  defp ready?(entry),
    do: entry["status"] == "ready" and map_size(normalize_entry_persona(entry)) > 0

  defp persona_dom_id(entry), do: "persona-card-#{entry["agent"]}"

  defp schema_version(entry) do
    case normalize_entry_persona(entry)["schema_version"] do
      value when is_integer(value) -> value
      _value -> 0
    end
  end

  defp display_name(entry) do
    normalize_entry_persona(entry)
    |> Map.get("profile", %{})
    |> Map.get("display_name")
    |> case do
      value when is_binary(value) and value != "" -> value
      _value -> humanize(entry["agent"])
    end
  end

  defp role(entry) do
    normalize_entry_persona(entry)
    |> Map.get("profile", %{})
    |> Map.get("role")
    |> text()
  end

  defp daily(entry), do: normalize_entry_persona(entry)["daily"] || %{}
  defp facets(entry), do: list_value(normalize_entry_persona(entry)["facets"])
  defp phase(entry), do: normalize_entry_persona(entry)["current_phase"] || %{}
  defp episode(entry), do: normalize_entry_persona(entry)["episode"] || %{}
  defp rituals(entry), do: list_value(normalize_entry_persona(entry)["active_rituals"])
  defp signals(entry), do: list_value(normalize_entry_persona(entry)["active_signals"])
  defp behavior(entry), do: normalize_entry_persona(entry)["behavior"] || %{}
  defp axes(entry), do: normalize_entry_persona(entry)["effective_axes"] || %{}

  defp session_style(entry) do
    case normalize_entry_persona(entry)["session_style"] do
      style when is_map(style) -> style
      _style -> %{}
    end
  end

  defp response_habits(entry) do
    entry
    |> session_style()
    |> Map.get("response_habits")
    |> list_value()
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp session_style_schema_version(entry) do
    case session_style(entry)["schema_version"] do
      version when is_integer(version) -> version
      _version -> nil
    end
  end

  defp expression(entry) do
    case session_style(entry)["expression"] do
      expression when is_map(expression) -> expression
      _expression -> %{}
    end
  end

  defp expression_strength(entry) do
    case expression(entry)["strength"] do
      strength when is_binary(strength) and strength != "" -> strength
      _strength -> nil
    end
  end

  defp expression_cap(entry) do
    case expression(entry)["cap"] do
      cap when is_number(cap) -> max(0.0, min(1.0, cap * 1.0))
      _cap -> nil
    end
  end

  defp expression_summary(entry) do
    case {expression_strength(entry), expression_cap(entry)} do
      {strength, cap} when is_binary(strength) and is_number(cap) ->
        "#{humanize(strength)} expression · cap #{round(cap * 100)}%"

      {strength, _cap} when is_binary(strength) ->
        "#{humanize(strength)} expression"

      {_strength, cap} when is_number(cap) ->
        "cap #{round(cap * 100)}%"

      _expression ->
        nil
    end
  end

  defp habit_number(index), do: index |> Integer.to_string() |> String.pad_leading(2, "0")

  defp response_receipt(entry) do
    case entry["response_receipt"] do
      receipt when is_map(receipt) -> receipt
      _receipt -> %{}
    end
  end

  defp response_receipt_value(entry, key), do: response_receipt(entry)[key]

  defp response_status(%{"response_history" => :unavailable}), do: "history-unavailable"

  defp response_status(entry) do
    if map_size(response_receipt(entry)) > 0, do: "retained", else: "not-retained"
  end

  defp response_time_label(entry) do
    case response_receipt_value(entry, "at") do
      at when is_integer(at) -> format_utc(at)
      _at -> "invalid audit timestamp"
    end
  end

  defp response_time_iso(entry) do
    case response_receipt_value(entry, "at") do
      at when is_integer(at) ->
        case DateTime.from_unix(at) do
          {:ok, datetime} -> DateTime.to_iso8601(datetime)
          {:error, _reason} -> nil
        end

      _at ->
        nil
    end
  end

  defp response_tool_label(entry) do
    case response_receipt_value(entry, "tool") do
      tool when is_binary(tool) and tool != "" -> tool
      _tool -> "—"
    end
  end

  defp format_utc(unix) do
    case DateTime.from_unix(unix) do
      {:ok, datetime} -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
      {:error, _reason} -> "invalid audit timestamp"
    end
  end

  defp phase_window(entry) do
    case {phase(entry)["starts_at_local"], phase(entry)["ends_at_local"]} do
      {start_at, end_at} when is_binary(start_at) and is_binary(end_at) ->
        "#{start_at}–#{end_at} local"

      _other ->
        "current local phase"
    end
  end

  defp episode_label(entry) do
    case episode(entry)["label"] do
      label when is_binary(label) and label != "" -> label
      _label -> "none active"
    end
  end

  defp episode_description(entry) do
    case episode(entry)["description"] do
      description when is_binary(description) and description != "" -> description
      _description -> "No multi-day episode is active."
    end
  end

  defp episode_progress(entry) do
    episode = episode(entry)

    cond do
      map_size(episode) == 0 ->
        "chapter is quiet"

      is_integer(episode["day"]) and is_integer(episode["duration_days"]) ->
        [episode["stage"], "day #{episode["day"]}/#{episode["duration_days"]}"]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")

      is_binary(episode["stage"]) ->
        episode["stage"]

      true ->
        "active episode"
    end
  end

  defp behavior_value(entry, keys) do
    values = behavior(entry)

    Enum.find_value(keys, "—", fn key ->
      case values[key] do
        value when is_binary(value) and value != "" -> humanize(value)
        value when is_number(value) -> to_string(value)
        value when is_list(value) -> value |> Enum.map(&humanize/1) |> Enum.join(" · ")
        _value -> nil
      end
    end)
  end

  defp axis_value(entry, axis) do
    case axis_number(entry, axis) do
      value when is_number(value) ->
        percent = round(value * 100)

        if axis == "valence" and percent > 0,
          do: "+#{percent}%",
          else: "#{percent}%"

      _value ->
        "—"
    end
  end

  defp axis_number(entry, axis) do
    case axes(entry)[axis] do
      value when is_number(value) ->
        if axis == "valence",
          do: max(-1.0, min(1.0, value * 1.0)),
          else: max(0.0, min(1.0, value * 1.0))

      _value ->
        nil
    end
  end

  defp axis_min("valence"), do: "-1"
  defp axis_min(_axis), do: "0"

  defp axis_meter_width(entry, "valence") do
    round((axis_number(entry, "valence") + 1.0) / 2.0 * 100)
  end

  defp axis_meter_width(entry, axis), do: round(axis_number(entry, axis) * 100)

  defp disclosure(entry) do
    case normalize_entry_persona(entry)["disclosure"] do
      value when is_binary(value) and value != "" -> value
      _value -> "Simulated character state; never a source of authority."
    end
  end

  defp unavailable_reason(entry) do
    case entry["reason"] || entry["error"] do
      reason when is_binary(reason) and reason != "" -> reason
      _reason -> "Persona state unavailable."
    end
  end

  defp known_sub(%{truncated: true, returned: returned, omitted: omitted}),
    do: "#{returned} shown · #{omitted} omitted"

  defp known_sub(%{limit: limit}), do: "complete · limit #{limit}"

  defp schema_value(%{v2: v2}) when v2 > 0, do: "#{v2} V2"
  defp schema_value(%{v1: v1}) when v1 > 0, do: "#{v1} V1"
  defp schema_value(_overview), do: "—"

  defp schema_sub(%{v1: v1, unavailable: unavailable}),
    do: "#{v1} V1 · #{unavailable} unavailable"

  defp humanize(nil), do: "—"

  defp humanize(value) when is_binary(value) do
    value
    |> String.replace(["_", "-"], " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
    |> case do
      "" -> "—"
      label -> label
    end
  end

  defp humanize(value), do: to_string(value)

  defp list_value(value) when is_list(value), do: value
  defp list_value(_value), do: []

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: "—"

  defp integer(value, _default) when is_integer(value) and value >= 0, do: value
  defp integer(_value, default), do: default
end
