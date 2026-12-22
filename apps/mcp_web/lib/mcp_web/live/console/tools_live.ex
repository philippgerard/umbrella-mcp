defmodule McpWeb.Console.ToolsLive do
  @moduledoc "The MCP tool registry plus a separately labelled catalog of HTTP intake routes."
  use McpWeb, :live_view
  import McpWeb.Console.Components

  @impl true
  def mount(_params, _session, socket) do
    groups =
      Mcp.Console.tool_specs()
      |> Enum.group_by(& &1.context)
      |> Enum.map(fn {ctx, tools} -> {ctx, Enum.sort_by(tools, & &1.name)} end)
      |> Enum.sort_by(&elem(&1, 0))

    {:ok,
     assign(socket,
       page_title: "Tools",
       groups: groups,
       total: Mcp.Registry.count(),
       http_intakes: http_intakes(),
       http_intakes_expanded: false,
       expanded_http_intakes: MapSet.new(),
       query: "",
       only_sensitive: false,
       expanded: MapSet.new(),
       expanded_tools: MapSet.new()
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    expanded =
      case params["ctx"] do
        ctx when is_binary(ctx) and ctx != "" -> MapSet.put(socket.assigns.expanded, ctx)
        _ -> socket.assigns.expanded
      end

    {:noreply, assign(socket, expanded: expanded)}
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket), do: {:noreply, assign(socket, query: q)}

  def handle_event("toggle_sensitive", _params, socket),
    do: {:noreply, assign(socket, only_sensitive: !socket.assigns.only_sensitive)}

  def handle_event("toggle_http_intakes", _params, socket),
    do: {:noreply, assign(socket, http_intakes_expanded: !socket.assigns.http_intakes_expanded)}

  def handle_event("toggle_http_intake", %{"id" => id}, socket) do
    if Enum.any?(socket.assigns.http_intakes, &(&1.id == id)) do
      expanded = socket.assigns.expanded_http_intakes

      expanded =
        if MapSet.member?(expanded, id),
          do: MapSet.delete(expanded, id),
          else: MapSet.put(expanded, id)

      {:noreply, assign(socket, expanded_http_intakes: expanded)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_http_intake", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_ctx", %{"ctx" => ctx}, socket) do
    expanded = socket.assigns.expanded

    expanded =
      if MapSet.member?(expanded, ctx),
        do: MapSet.delete(expanded, ctx),
        else: MapSet.put(expanded, ctx)

    {:noreply, assign(socket, expanded: expanded)}
  end

  def handle_event("toggle_tool", %{"name" => name}, socket) do
    set = socket.assigns.expanded_tools

    set =
      if MapSet.member?(set, name),
        do: MapSet.delete(set, name),
        else: MapSet.put(set, name)

    {:noreply, assign(socket, expanded_tools: set)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, view: build_view(assigns))

    ~H"""
    <.console_layout active={:tools} path="~/tools" flash={@flash}>
      <.prompt path="~/tools" cmd="ls tools/" />
      <.cmd_note>
        {@total} MCP tools across {length(@groups)} contexts
        <a
          id="http-intake-jump"
          href="#http-intake-toggle"
          aria-label={"Jump to #{length(@http_intakes)} separate HTTP intake endpoints"}
          class="faint inline-block ml-4"
        >
          related: {length(@http_intakes)} separate HTTP intake endpoints
          <span aria-hidden="true">↓</span>
        </a>
      </.cmd_note>

      <section id="mcp-tools-registry" aria-label="MCP registry">
        <.section_title>MCP registry</.section_title>

        <div class="tc-filterbar flex items-center gap-3 mb-[18px] flex-wrap">
          <form id="tools-search" phx-change="search" class="flex-1 min-w-[240px]">
            <div class="tc-field" style="border-radius:7px">
              <span class="sigil">/</span>
              <input
                id="toolsearch"
                type="text"
                name="q"
                value={@query}
                autocomplete="off"
                phx-debounce="120"
                placeholder={"filter #{@total} MCP tools — name or scope…"}
              />
            </div>
          </form>
          <button
            type="button"
            phx-click="toggle_sensitive"
            aria-pressed={to_string(@only_sensitive)}
            class={["tc-btn tc-btn-sm tc-btn-toggle", @only_sensitive && "on"]}
          >
            {if(@only_sensitive, do: "●", else: "○")} sensitive only
          </button>
          <span id="mcp-tools-count" class="faint text-xs" aria-live="polite">
            {@view.count_label}
          </span>
        </div>

        <div class="flex flex-col gap-[11px]">
          <div :for={g <- @view.groups} class="tc-card">
            <button
              type="button"
              phx-click="toggle_ctx"
              phx-value-ctx={g.ctx}
              aria-expanded={to_string(g.expanded)}
              aria-controls={"ctx-#{g.ctx}"}
              class="tc-acc-head flex-wrap gap-y-[6px]"
            >
              <span class="flex items-center gap-[10px] min-w-0 flex-1">
                <span class={["tc-caret", g.expanded && "open"]}>▸</span>
                <span class="text-[14px] font-extrabold green break-words">{g.ctx}/</span>
                <span class="text-xs faint">{g.count_label}</span>
              </span>
              <span class="flex gap-[5px] flex-wrap">
                <span :for={s <- g.scopes} class={["tc-chip sm", scope_class(s)]}>{s}</span>
              </span>
            </button>
            <div :if={g.expanded} id={"ctx-#{g.ctx}"}>
              <div :for={t <- g.tools} style="border-top:1px solid var(--line-3)">
                <button
                  type="button"
                  phx-click="toggle_tool"
                  phx-value-name={t.name}
                  class="tc-tool-row w-full flex items-center justify-between flex-wrap gap-y-[6px] text-left"
                  style="padding:9px 18px 9px 40px"
                  aria-expanded={to_string(t.expanded)}
                  aria-controls={"tool-#{tool_id(t.name)}"}
                  title={t.description}
                >
                  <span class="text-[13px] min-w-0 flex-1 break-words" style="color:var(--ink-2)">
                    <span class="faint">{t.ctx}.</span>{t.short}
                  </span>
                  <span class="flex items-center gap-[5px] flex-wrap">
                    <span :for={s <- t.scopes} class={["tc-chip sm", scope_class(s)]}>{s}</span>
                    <span :if={t.description} class={["tc-caret", t.expanded && "open"]}>▸</span>
                  </span>
                </button>
                <div
                  :if={t.expanded and t.description}
                  id={"tool-#{tool_id(t.name)}"}
                  class="tc-tool-desc"
                  style="padding:0 18px 12px 40px"
                >
                  <p class="text-[12.5px] leading-[1.6]" style="color:var(--ink-2)">
                    {t.description}
                  </p>
                </div>
                <p
                  :if={t.expanded and is_nil(t.description)}
                  class="faint text-[12px]"
                  style="padding:0 18px 12px 40px"
                >
                  # no description
                </p>
              </div>
            </div>
          </div>
        </div>
      </section>

      <section id="http-intake-endpoints" aria-label="HTTP intake endpoints" class="mt-7">
        <div class="tc-card">
          <button
            id="http-intake-toggle"
            type="button"
            phx-click="toggle_http_intakes"
            aria-expanded={to_string(@http_intakes_expanded)}
            aria-controls="http-intake-list"
            aria-label={"HTTP intake endpoints, #{length(@http_intakes)} separate from MCP"}
            class="tc-acc-head flex-wrap gap-y-[6px] text-left"
          >
            <span class="flex items-center gap-[10px] gap-y-[6px] min-w-0 basis-full shrink-0 flex-wrap">
              <span class={["tc-caret", @http_intakes_expanded && "open"]} aria-hidden="true">
                ▸
              </span>
              <span class="text-[13px] font-extrabold break-words">HTTP intake endpoints</span>
              <span class="tc-http-count">
                {length(@http_intakes)} · separate from MCP
              </span>
            </span>
            <span class="faint basis-full shrink-0 pl-[21px] text-[11.5px] font-normal leading-[1.5]">
              designated machine routes · operation-specific credentials · excluded from MCP
              <span class="mono">tools/list</span>
            </span>
          </button>

          <div id="http-intake-list" role="list" hidden={!@http_intakes_expanded}>
            <article
              :for={endpoint <- @http_intakes}
              id={"http-intake-#{endpoint.id}"}
              role="listitem"
              class="border-t"
              style="border-color:var(--line-3)"
            >
              <button
                id={"http-intake-#{endpoint.id}-toggle"}
                type="button"
                phx-click="toggle_http_intake"
                phx-value-id={endpoint.id}
                aria-expanded={to_string(MapSet.member?(@expanded_http_intakes, endpoint.id))}
                aria-controls={"http-intake-#{endpoint.id}-description"}
                class="tc-tool-row tc-intake-row w-full flex items-center justify-between flex-wrap text-left"
              >
                <span class="tc-intake-identity">
                  <span class="tc-http-method">{endpoint.method}</span>
                  <code class="tc-intake-path blue text-[13px] font-bold">{endpoint.path}</code>
                </span>
                <span class="tc-intake-meta">
                  <span>auth: {endpoint.auth}</span>
                  <span class="tc-intake-sep" aria-hidden="true">·</span>
                  <span>{endpoint.access}</span>
                  <span class="tc-intake-sep" aria-hidden="true">·</span>
                  <span>non-MCP</span>
                  <span
                    class={[
                      "tc-caret",
                      MapSet.member?(@expanded_http_intakes, endpoint.id) && "open"
                    ]}
                    aria-hidden="true"
                  >
                    ▸
                  </span>
                </span>
              </button>
              <div
                id={"http-intake-#{endpoint.id}-description"}
                class="tc-tool-desc tc-intake-desc"
                hidden={!MapSet.member?(@expanded_http_intakes, endpoint.id)}
              >
                <p class="text-[12.5px] leading-[1.55]" style="color:var(--ink-2)">
                  {endpoint.description}
                </p>
              </div>
            </article>
          </div>
        </div>
      </section>
    </.console_layout>
    """
  end

  # ── view model ──────────────────────────────────────────────────────────────

  defp build_view(assigns) do
    q = assigns.query |> String.trim() |> String.downcase()
    sens = assigns.only_sensitive
    filtering? = q != "" or sens

    {groups, shown_total} =
      Enum.reduce(assigns.groups, {[], 0}, fn {ctx, tools}, {acc, n} ->
        decorated = Enum.map(tools, &decorate(ctx, &1, assigns.expanded_tools))
        total = length(decorated)

        shown =
          decorated
          |> then(&if(sens, do: Enum.filter(&1, fn t -> t.sensitive end), else: &1))
          |> then(&if(q != "", do: Enum.filter(&1, fn t -> matches?(t, q) end), else: &1))

        cond do
          filtering? and shown == [] ->
            {acc, n}

          true ->
            expanded = if filtering?, do: shown != [], else: MapSet.member?(assigns.expanded, ctx)

            group = %{
              ctx: ctx,
              tools: shown,
              expanded: expanded,
              scopes: context_scopes(decorated),
              count_label: "(#{total})"
            }

            {[group | acc], n + length(shown)}
        end
      end)

    count_label =
      if filtering?,
        do: "#{shown_total}/#{assigns.total} MCP tools match",
        else: "#{assigns.total} MCP tools"

    %{groups: Enum.reverse(groups), count_label: count_label}
  end

  defp decorate(ctx, %{name: name, scopes: scopes} = spec, expanded_tools) do
    short = name |> String.split(".", parts: 2) |> List.last()

    %{
      ctx: ctx,
      short: short,
      name: name,
      scopes: scopes,
      description: spec[:description],
      expanded: MapSet.member?(expanded_tools, name),
      sensitive: Enum.any?(scopes, &sensitive_scope?/1)
    }
  end

  # A DOM-safe id from a dotted tool name (e.g. "food.log_food" -> "food-log_food").
  defp tool_id(name), do: String.replace(name, ".", "-")

  defp matches?(t, q),
    do:
      String.contains?(String.downcase(t.name), q) or
        Enum.any?(t.scopes, &String.contains?(String.downcase(&1), q)) or
        (is_binary(t.description) and String.contains?(String.downcase(t.description), q))

  defp context_scopes(decorated),
    do: decorated |> Enum.flat_map(& &1.scopes) |> Enum.uniq() |> Enum.sort()

  defp http_intakes, do: McpWeb.Router.http_intakes()

  # The sensitive badge must reflect the same judgment the Connections page
  # ENFORCES (passkey-staged scope additions) — not the presentational chip
  # tone, which previously disagreed for bank:* scopes.
  defp sensitive_scope?(s), do: Mcp.Auth.Config.sensitive_scope?(s)
end
