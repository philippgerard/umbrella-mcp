defmodule McpWeb.Console.RequestsLive do
  @moduledoc """
  MCP request log (§observability). Every `tools/call` captured at the tool
  `execute/2` seam — arguments, result, calling connection (+ granted scope at
  call time), status and duration. Filterable; each row expands to the full
  request/response with a pretty/raw JSON toggle. Owner-only.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components

  @empty_filters %{"client_id" => "", "tool" => "", "status" => "", "query" => ""}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Requests",
       filters: @empty_filters,
       selected: nil,
       mode: "pretty",
       conn_names: conn_names()
     )
     |> load()}
  end

  defp conn_names do
    Mcp.Console.connections() |> Map.new(&{&1.client_id, &1.client_name})
  rescue
    _ -> %{}
  end

  defp load(socket) do
    f = socket.assigns.filters

    assign(socket,
      entries:
        Mcp.RequestLog.recent(
          limit: 150,
          client_id: f["client_id"],
          tool: f["tool"],
          status: f["status"],
          query: f["query"]
        ),
      total: Mcp.RequestLog.count(),
      clients: Mcp.RequestLog.clients(),
      tools: Mcp.RequestLog.tools_seen()
    )
  end

  @impl true
  def handle_event("filter", params, socket) do
    filters = Map.merge(socket.assigns.filters, Map.take(params, ~w(client_id tool status query)))
    {:noreply, socket |> assign(filters: filters) |> load()}
  end

  def handle_event("select", %{"id" => id}, socket) do
    id = String.to_integer(id)
    {:noreply, assign(socket, selected: if(socket.assigns.selected == id, do: nil, else: id))}
  end

  def handle_event("toggle_mode", _params, socket),
    do:
      {:noreply,
       assign(socket, mode: if(socket.assigns.mode == "pretty", do: "raw", else: "pretty"))}

  def handle_event("clear", _params, socket),
    do: {:noreply, socket |> assign(filters: @empty_filters, selected: nil) |> load()}

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:requests} path="~/requests" flash={@flash}>
      <.prompt path="~/requests" cmd="tail -f requests.log" />
      <.cmd_note>
        every tools/call — arguments, result, calling connection + granted scope, status and duration ·
        full bodies · {@total} retained (rolling last 2000 · 30 days)
      </.cmd_note>

      <form
        phx-change="filter"
        id="reqfilter"
        class="tc-filterbar flex flex-wrap items-center gap-2 mb-[18px]"
      >
        <div class="tc-field flex-1 min-w-[200px]" style="border-radius:7px">
          <span class="sigil">/</span>
          <input
            type="text"
            name="query"
            value={@filters["query"]}
            autocomplete="off"
            phx-debounce="200"
            placeholder="filter — tool / args / result…"
          />
        </div>
        <select name="client_id" class="tc-select strong" style="width:auto">
          <option value="">all clients</option>
          <option :for={c <- @clients} value={c} selected={@filters["client_id"] == c}>
            {client_label(@conn_names, c)}
          </option>
        </select>
        <select name="tool" class="tc-select strong" style="width:auto">
          <option value="">all tools</option>
          <option :for={t <- @tools} value={t} selected={@filters["tool"] == t}>{t}</option>
        </select>
        <select name="status" class="tc-select strong" style="width:auto">
          <option value="">any</option>
          <option value="ok" selected={@filters["status"] == "ok"}>ok</option>
          <option value="error" selected={@filters["status"] == "error"}>error</option>
        </select>
        <button type="button" phx-click="clear" class="tc-btn tc-btn-sm">clear</button>
      </form>

      <p :if={@entries == []} class="tc-empty">
        ∅ no requests logged yet — make a tools/call and it shows here
      </p>

      <div :if={@entries != []} class="tc-card mb-4">
        <table class="tc-table tc-reflow">
          <thead>
            <tr>
              <th scope="col">TIME</th><th scope="col">CLIENT</th><th scope="col">TOOL</th>
              <th scope="col">STATUS</th>
              <th scope="col" style="text-align:right">DUR</th>
            </tr>
          </thead>
          <tbody>
            <%= for e <- @entries do %>
              <tr
                class={["clickable", @selected == e.id && "tc-row-active"]}
                role="button"
                tabindex="0"
                aria-expanded={to_string(@selected == e.id)}
                aria-controls={"req-detail-#{e.id}"}
                phx-click="select"
                phx-value-id={e.id}
                phx-keydown="select"
                phx-key="Enter"
              >
                <td class="text-[12px] muted" data-label="time">{abs_time(e.at)}</td>
                <td class="text-[12px]" data-label="client">
                  {client_label(@conn_names, e.client_id)}
                </td>
                <td class="mono text-[12.5px]" style="color:var(--ink-2)" data-label="tool">
                  {e.tool}
                </td>
                <td data-label="status">
                  <span class={["tc-pill", status_pill(e.status)]}>{e.status}</span>
                </td>
                <td class="text-[12px] faint" style="text-align:right" data-label="dur">
                  {e.duration_ms}ms
                </td>
              </tr>
              <tr :if={@selected == e.id} id={"req-detail-#{e.id}"}>
                <td colspan="5" class="tc-detail-cell" style="padding:0">
                  <div style="padding:16px 20px;background:#faf8f0">
                    <div class="flex items-center justify-between mb-3 flex-wrap gap-2">
                      <div class="text-[12px] faint">
                        <span class="mono" style="color:var(--ink-2)">{e.tool}</span>
                        · #{e.id} · {abs_time(e.at)} · {e.duration_ms}ms · scope
                        <span class="muted">{e.scope || "—"}</span>
                      </div>
                      <button type="button" phx-click="toggle_mode" class="tc-btn tc-btn-sm">
                        view: {@mode}
                      </button>
                    </div>
                    <div class="grid gap-3 tc-rowgrid" style="grid-template-columns:1fr 1fr">
                      <div>
                        <div
                          class="tc-row-head"
                          style="background:transparent;border:0;padding:0 0 6px"
                        >
                          REQUEST
                        </div>
                        <pre class="tc-pre">{format(e.params_json, @mode)}</pre>
                      </div>
                      <div>
                        <div
                          class="tc-row-head"
                          style="background:transparent;border:0;padding:0 0 6px"
                        >
                          RESPONSE
                        </div>
                        <pre class="tc-pre">{format(e.result_json, @mode)}</pre>
                      </div>
                    </div>
                  </div>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </.console_layout>
    """
  end

  defp client_label(_names, nil), do: "—"

  defp client_label(names, cid) do
    case Map.get(names, cid) do
      nil -> short(cid)
      name -> name
    end
  end

  defp short(s) when is_binary(s) and byte_size(s) > 16, do: binary_part(s, 0, 14) <> "…"
  defp short(s), do: s

  defp status_pill("ok"), do: "tc-pill-ok"
  defp status_pill("error"), do: "tc-pill-err"
  defp status_pill(_), do: "tc-pill-idle"

  defp format(nil, _mode), do: "—"
  # raw mode: the stored JSON verbatim (HEEX escapes it).
  defp format(json, "raw"), do: json

  # pretty mode: syntax-highlighted, indented JSON. String values that are
  # themselves JSON documents (e.g. the MCP `content[].text` payload) are
  # unwrapped and rendered inline instead of shown as an escaped blob.
  defp format(json, _pretty) do
    case decode_ordered(json) do
      {:ok, term} -> Phoenix.HTML.raw(hl(term, 1))
      :error -> lenient(json)
    end
  rescue
    _ -> json
  end

  defp decode_ordered(json) do
    case Jason.decode(json, objects: :ordered_objects) do
      {:ok, term} -> {:ok, term}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # ── JSON → highlighted iodata (depth = current indent level) ────────────────
  @indent "  "

  defp hl(%Jason.OrderedObject{values: []}, _d), do: punct("{}")

  defp hl(%Jason.OrderedObject{values: kvs}, d) do
    rows =
      kvs
      |> Enum.map(fn {k, v} -> [pad(d), key(k), punct(": "), hl(v, d + 1)] end)
      |> Enum.intersperse([punct(","), "\n"])

    [punct("{"), "\n", rows, "\n", pad(d - 1), punct("}")]
  end

  defp hl([], _d), do: punct("[]")

  defp hl(list, d) when is_list(list) do
    rows =
      list
      |> Enum.map(fn v -> [pad(d), hl(v, d + 1)] end)
      |> Enum.intersperse([punct(","), "\n"])

    [punct("["), "\n", rows, "\n", pad(d - 1), punct("]")]
  end

  defp hl(s, d) when is_binary(s) do
    case embedded(s) do
      {:ok, term} -> [span("j-embed", "«json» "), hl(term, d)]
      :error -> span("j-str", esc(Jason.encode!(s)))
    end
  end

  defp hl(n, _d) when is_integer(n) or is_float(n), do: span("j-num", to_string(n))
  defp hl(true, _d), do: span("j-bool", "true")
  defp hl(false, _d), do: span("j-bool", "false")
  defp hl(nil, _d), do: span("j-null", "null")

  # A string whose contents are themselves a JSON object/array → the parsed term.
  defp embedded(s) do
    t = String.trim_leading(s)

    if t != "" and String.first(t) in ["{", "["] do
      case Jason.decode(s, objects: :ordered_objects) do
        {:ok, %Jason.OrderedObject{} = o} -> {:ok, o}
        {:ok, l} when is_list(l) -> {:ok, l}
        _ -> :error
      end
    else
      :error
    end
  rescue
    _ -> :error
  end

  defp pad(d) when d > 0, do: String.duplicate(@indent, d)
  defp pad(_), do: ""

  defp key(k), do: span("j-key", esc(Jason.encode!(to_string(k))))
  defp punct(s), do: span("j-punct", s)
  defp span(class, content), do: [~s(<span class="), class, ~s(">), content, "</span>"]
  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  # ── lenient fallback: truncated / non-JSON bodies ───────────────────────────
  # When a body is truncated (the request log caps body size) or otherwise isn't
  # valid JSON, full decoding fails. Rather than dump the raw double-escaped
  # string (a wall of `\"`), soften one layer of string-escaping and colour
  # JSON-ish tokens best-effort, even though the structure is incomplete.
  @lenient_re ~r/("(?:[^"\\]|\\.)*"?)(\s*:)?|(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)|\b(true|false|null)\b/

  defp lenient(json) do
    {body, truncated?} =
      case String.split(json, "…[truncated]", parts: 2) do
        [b, _] -> {b, true}
        [b] -> {b, false}
      end

    safe = body |> soften() |> html_chars()
    colored = Regex.replace(@lenient_re, safe, &color_token/5)

    tail = if truncated?, do: ~s|<span class="j-embed"> … (truncated)</span>|, else: ""
    Phoenix.HTML.raw(colored <> tail)
  end

  # Colour one regex match. Args: whole match + the 4 capture groups
  # (string, optional trailing colon, number, keyword). Unmatched groups are "".
  defp color_token(_w, str, colon, _n, _k) when str != "" and colon != "",
    do: sstr("j-key", str) <> sstr("j-punct", colon)

  defp color_token(_w, str, _c, _n, _k) when str != "", do: sstr("j-str", str)
  defp color_token(_w, _s, _c, num, _k) when num != "", do: sstr("j-num", num)
  defp color_token(_w, _s, _c, _n, "null"), do: sstr("j-null", "null")
  defp color_token(_w, _s, _c, _n, kw) when kw != "", do: sstr("j-bool", kw)
  defp color_token(whole, _s, _c, _n, _k), do: whole

  # Soften one layer of JSON string-escaping so the embedded payload reads as
  # text instead of `\"...\"`. Best-effort (display only), not a strict decoder.
  defp soften(s) do
    s
    |> String.replace("\\n", "\n")
    |> String.replace("\\t", "  ")
    |> String.replace("\\r", "")
    |> String.replace("\\/", "/")
    |> String.replace(~S(\"), "\"")
    |> String.replace("\\\\", "\\")
  end

  # Neutralise HTML metacharacters but keep `"` (literal quotes are fine in a
  # text node and the colour regex needs them). Tokens are then wrapped without
  # re-escaping, so there is no double-escaping or injection.
  defp html_chars(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp sstr(class, content), do: ~s(<span class=") <> class <> ~s(">) <> content <> "</span>"
end
