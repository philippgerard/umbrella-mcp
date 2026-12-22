defmodule McpWeb.Console.LlmLive do
  @moduledoc """
  LLM Console (§13.7): pick the model per MCP/context (D4 — allow-list-validated
  runtime override) and see cost per month per MCP (D3 — over the metadata-only
  ledger). The gateway is internal; this is the only place its routing is tuned.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components
  alias McpWeb.Console.Charts

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "LLM", owner: Mcp.Auth.Config.owner_username()) |> load()}
  end

  defp load(socket) do
    monthly = Mcp.Llm.Stats.monthly_by_context()
    today = Date.utc_today()
    period = socket.assigns[:period] || :rolling
    labels = period_labels(period, today)

    assign(socket,
      models: Mcp.Llm.Overrides.allow_list(),
      contexts: context_rows(monthly),
      monthly: monthly,
      by_model: Mcp.Llm.Stats.monthly_by_context_and_model(),
      totals: Mcp.Llm.Stats.current_month_totals(),
      period: period,
      years: ledger_years(monthly),
      bars: Charts.monthly_bars(monthly, labels),
      pie: Charts.context_donut(monthly, labels)
    )
  end

  # The bar chart / donut window is a rolling last-12-months by default; the
  # period switcher pins it to a specific calendar year so history stays
  # reachable once the rolling window has slid past it (the tables keep it all).
  defp period_labels(:rolling, today), do: Charts.month_window(today, 12)
  defp period_labels({:year, year}, _today), do: Charts.year_months(year)

  # Distinct calendar years present in the ledger, newest first — the year buttons.
  defp ledger_years(monthly) do
    monthly
    |> Enum.map(&String.slice(&1.month, 0, 4))
    |> Enum.uniq()
    |> Enum.sort(:desc)
  end

  defp context_rows(monthly) do
    cfg = Application.get_env(:mcp, Mcp.Llm, [])
    route_ctxs = (cfg[:routes] || %{}) |> Map.keys() |> Enum.map(&ctx_of/1)
    ledger_ctxs = Enum.map(monthly, & &1.context)

    (route_ctxs ++ ledger_ctxs)
    |> Enum.reject(&(&1 in [nil, "(none)"]))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn ctx ->
      override = Mcp.Llm.Overrides.model_for(ctx, nil)
      {provider, effective} = Mcp.Llm.resolve_route(ctx, nil, nil)
      %{context: ctx, override: override, effective: effective, provider: provider}
    end)
  end

  defp ctx_of({c, _task}), do: c
  defp ctx_of(c) when is_binary(c), do: c
  defp ctx_of(_), do: nil

  @impl true
  def handle_event("set_model", %{"context" => ctx, "model" => ""}, socket) do
    Mcp.Llm.Overrides.clear(ctx, nil)
    Mcp.Approvals.console_audit(socket.assigns.owner, "llm_model_reset", ctx)
    {:noreply, socket |> put_flash(:info, "#{ctx} reset to its default model.") |> load()}
  end

  def handle_event("set_model", %{"context" => ctx, "model" => model}, socket) do
    socket =
      case Mcp.Llm.Overrides.set(ctx, nil, model, "console:#{socket.assigns.owner}") do
        {:ok, _} ->
          Mcp.Approvals.console_audit(
            socket.assigns.owner,
            "llm_model_override",
            "#{ctx}=#{model}"
          )

          put_flash(socket, :info, "#{ctx} now uses #{model}.")

        {:error, :not_allowed} ->
          put_flash(socket, :error, "#{model} is not in the allow-list.")
      end

    {:noreply, load(socket)}
  end

  def handle_event("reset_model", %{"context" => ctx}, socket) do
    Mcp.Llm.Overrides.clear(ctx, nil)
    Mcp.Approvals.console_audit(socket.assigns.owner, "llm_model_reset", ctx)
    {:noreply, socket |> put_flash(:info, "#{ctx} reset to its default model.") |> load()}
  end

  def handle_event("refresh_models", _params, socket) do
    Mcp.Llm.Models.refresh()
    Process.send_after(self(), :reload_models, 2_500)
    {:noreply, put_flash(socket, :info, "Refreshing the model catalog from OpenRouter…")}
  end

  def handle_event("set_period", %{"period" => "rolling"}, socket) do
    {:noreply, socket |> assign(period: :rolling) |> load()}
  end

  def handle_event("set_period", %{"period" => year}, socket) do
    {:noreply, socket |> assign(period: {:year, year}) |> load()}
  end

  @impl true
  def handle_info(:reload_models, socket), do: {:noreply, load(socket)}

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:llm} path="~/llm" flash={@flash}>
      <.prompt path="~/llm" cmd="llm stat --month" />

      <div class="tc-statgrid grid grid-cols-1 sm:grid-cols-3 mb-7">
        <.stat
          label={"SPEND_#{@totals.month}"}
          value={"$#{money(@totals.cost_usd)}"}
          size="sm"
          tone="green"
        />
        <.stat
          label="TOKENS_MONTH"
          value={thousands(@totals.total_tokens)}
          size="sm"
          tone={zero_tone(@totals.total_tokens)}
        />
        <.stat
          label="EXTERNAL_LLM_CALLS_MONTH"
          value={thousands(@totals.calls)}
          size="sm"
          tone={zero_tone(@totals.calls)}
        />
      </div>

      <div class="flex items-center justify-between flex-wrap gap-2 mb-2">
        <span class="tc-h2" style="margin:0">model_per_context</span>
        <div class="flex items-center gap-3">
          <span class="faint text-[11px]">{catalog_caption()}</span>
          <button type="button" phx-click="refresh_models" class="tc-btn tc-btn-sm">refresh catalog</button>
        </div>
      </div>
      <p class="tc-note">
        # the ledger below spans every provider (OpenRouter routes + the vault's first-party
        Mistral) · the catalog + overrides apply to OpenRouter-routed contexts only (live
        account catalog, 24h-cached; the gateway re-validates on every call; OpenRouter
        enforces your data/ZDR policy) · first-party routes are pinned in code
      </p>
      <p :if={@contexts == []} class="tc-empty mb-7">∅ no llm-using contexts yet</p>

      <div :if={@contexts != []} class="tc-card mb-7">
        <div
          class="grid tc-rowgrid tc-rowgrid-head"
          style="grid-template-columns:1fr 1.4fr 1.6fr;gap:14px"
        >
          <div>CONTEXT</div>
          <div>EFFECTIVE</div>
          <div>OVERRIDE</div>
        </div>
        <div
          :for={c <- @contexts}
          class="grid items-center tc-rowgrid"
          style="grid-template-columns:1fr 1.4fr 1.6fr;gap:14px;padding:13px 20px;border-top:1px solid var(--line-3)"
        >
          <div class="text-[14px] font-extrabold green">{c.context}/</div>
          <div class="text-[12.5px] mono blue break-words">
            {c.effective}
            <span :if={c.provider != :openrouter} class="tc-chip sm tc-chip-read">
              {c.provider}
            </span>
          </div>
          <div :if={c.provider == :openrouter} class="flex items-center gap-2">
            <form id={"llm-model-#{c.context}"} phx-change="set_model" class="flex-1 min-w-0">
              <input type="hidden" name="context" value={c.context} />
              <select name="model" class="tc-select strong" style="max-width:100%">
                <option value="" selected={is_nil(c.override)}>— default —</option>
                <option :for={m <- @models} value={m} selected={c.override == m}>{m}</option>
              </select>
            </form>
            <button
              :if={c.override}
              class="tc-btn-link"
              phx-click="reset_model"
              phx-value-context={c.context}
            >
              reset
            </button>
          </div>
          <div :if={c.provider != :openrouter} class="text-[11.5px] faint">
            first-party {c.provider} route — pinned in code, not overridable here
          </div>
        </div>
      </div>

      <div class="grid grid-cols-1 lg:grid-cols-2 gap-5 mb-7">
        <div>
          <div class="flex items-center justify-between flex-wrap gap-2 mb-2">
            <span class="tc-h2" style="margin:0">
              cost_per_month <span class="dim">· {period_label(@period)}</span>
            </span>
            <div class="flex items-center gap-1 flex-wrap">
              <button
                type="button"
                phx-click="set_period"
                phx-value-period="rolling"
                class={period_btn(@period == :rolling)}
              >
                12mo
              </button>
              <button
                :for={y <- @years}
                type="button"
                phx-click="set_period"
                phx-value-period={y}
                class={period_btn(@period == {:year, y})}
              >
                {y}
              </button>
            </div>
          </div>
          <div class="tc-card tc-card-pad">
            <p :if={@bars.empty?} class="tc-empty" style="margin:0">
              ∅ no cost recorded · {period_label(@period)}
            </p>
            <div :if={!@bars.empty?}>
              <div
                class="flex items-center justify-between mb-3 faint"
                style="font-size:11px;letter-spacing:0.04em"
              >
                <span class="mono">{@bars.range}</span>
                <span class="mono">max ${fmt(@bars.max)} · Σ ${fmt(@bars.total)}</span>
              </div>
              <svg
                viewBox={"0 0 #{@bars.w} #{@bars.h}"}
                width="100%"
                role="img"
                aria-label="cost per month over the last 12 months"
                style="display:block;overflow:visible"
              >
                <line
                  x1="0"
                  y1={@bars.baseline}
                  x2={@bars.w}
                  y2={@bars.baseline}
                  stroke="var(--line)"
                  stroke-width="1"
                />
                <g :for={b <- @bars.bars}>
                  <rect x={b.x} y={b.y} width={b.w} height={b.h} rx="2" fill="var(--green)" />
                  <text
                    :if={b.cost_usd > 0.0}
                    x={b.cx}
                    y={b.y - 5}
                    text-anchor="middle"
                    font-size="9"
                    fill="var(--ink-3)"
                    font-family="'JetBrains Mono', monospace"
                  >
                    ${fmt(b.cost_usd)}
                  </text>
                  <text
                    x={b.cx}
                    y={@bars.baseline + 16}
                    text-anchor="middle"
                    font-size="11"
                    fill="var(--ink-4)"
                    font-family="'JetBrains Mono', monospace"
                  >
                    {b.short}
                  </text>
                </g>
              </svg>
            </div>
          </div>
        </div>

        <div>
          <.section_title>cost_share <span class="dim">· by context</span></.section_title>
          <div class="tc-card tc-card-pad">
            <p :if={@pie.empty?} class="tc-empty" style="margin:0">
              ∅ no cost recorded · {period_label(@period)}
            </p>
            <div :if={!@pie.empty?} class="flex items-center gap-6 flex-wrap">
              <svg
                viewBox="0 0 42 42"
                width="150"
                height="150"
                role="img"
                aria-label="cost share by context"
                style="flex:none"
              >
                <circle
                  cx="21"
                  cy="21"
                  r="15.915"
                  fill="transparent"
                  stroke="var(--line-2)"
                  stroke-width="4.5"
                />
                <circle
                  :for={s <- @pie.slices}
                  cx="21"
                  cy="21"
                  r="15.915"
                  fill="transparent"
                  stroke={s.colour}
                  stroke-width="4.5"
                  stroke-dasharray={s.dash}
                  stroke-dashoffset={s.offset}
                />
                <text
                  x="21"
                  y="19.3"
                  text-anchor="middle"
                  font-size="3"
                  fill="var(--ink-4)"
                  font-family="'JetBrains Mono', monospace"
                >
                  TOTAL
                </text>
                <text
                  x="21"
                  y="24.5"
                  text-anchor="middle"
                  font-size="5"
                  font-weight="700"
                  fill="var(--ink)"
                  font-family="'JetBrains Mono', monospace"
                >
                  ${fmt(@pie.total)}
                </text>
              </svg>
              <div class="flex-1" style="min-width:210px">
                <div
                  :for={s <- @pie.slices}
                  class="flex items-center gap-2"
                  style="padding:4px 0;font-size:12.5px"
                >
                  <span style={"width:11px;height:11px;border-radius:3px;flex:none;background:#{s.colour}"}></span>
                  <span class="mono green" style="flex:1;min-width:0" title={s.context}>{s.context}</span>
                  <span class="mono" style="color:var(--ink-3)">{pct(s.pct)}%</span>
                  <span class="mono" style="width:90px;text-align:right">${fmt(s.cost_usd)}</span>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>

      <.section_title>cost_per_context</.section_title>
      <p :if={@monthly == []} class="tc-empty mb-7">∅ no llm calls recorded yet</p>

      <div :if={@monthly != []} class="tc-card mb-7">
        <table class="tc-table tc-reflow">
          <thead>
            <tr>
              <th>MONTH</th><th>CONTEXT</th>
              <th style="text-align:right">CALLS</th>
              <th style="text-align:right">TOKENS</th>
              <th style="text-align:right">COST</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={r <- @monthly}>
              <td class="mono" data-label="month">{r.month}</td>
              <td class="mono green" data-label="context">{r.context}</td>
              <td style="text-align:right" data-label="calls">{thousands(r.calls)}</td>
              <td style="text-align:right" data-label="tokens">{thousands(r.total_tokens)}</td>
              <td style="text-align:right" data-label="cost">${fmt(r.cost_usd)}</td>
            </tr>
          </tbody>
        </table>
      </div>

      <.section_title>cost_per_model</.section_title>
      <p :if={@by_model == []} class="tc-empty">∅ no llm calls recorded yet</p>

      <div :if={@by_model != []} class="tc-card">
        <table class="tc-table tc-reflow">
          <thead>
            <tr>
              <th>MONTH</th><th>CONTEXT</th><th>MODEL</th>
              <th style="text-align:right">CALLS</th>
              <th style="text-align:right">TOKENS</th>
              <th style="text-align:right">COST</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={r <- @by_model}>
              <td class="mono" data-label="month">{r.month}</td>
              <td class="mono green" data-label="context">{r.context}</td>
              <td class="mono blue break-words" data-label="model">{r.model}</td>
              <td style="text-align:right" data-label="calls">{thousands(r.calls)}</td>
              <td style="text-align:right" data-label="tokens">{thousands(r.total_tokens)}</td>
              <td style="text-align:right" data-label="cost">${fmt(r.cost_usd)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </.console_layout>
    """
  end

  defp zero_tone(0), do: "dim"
  defp zero_tone(_), do: nil

  defp catalog_caption do
    case Mcp.Llm.Models.fetched_at() do
      t when is_integer(t) -> "#{Mcp.Llm.Models.count()} models · refreshed #{rel_time(t)}"
      _ -> "config fallback — catalog loading…"
    end
  end

  # Headline spend tile: 2 decimals. The detail tables keep fmt/1's 4 decimals,
  # where per-model / per-month sub-cent costs would otherwise round to $0.00.
  defp money(n) when is_number(n), do: :erlang.float_to_binary(n * 1.0, decimals: 2)
  defp money(_), do: "0.00"

  defp fmt(n) when is_number(n), do: :erlang.float_to_binary(n * 1.0, decimals: 4)
  defp fmt(_), do: "0.0000"

  # Group thousands for readable counts (1234567 -> "1,234,567").
  defp thousands(n) when is_integer(n) and n < 0, do: "-" <> thousands(-n)

  defp thousands(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp thousands(n) when is_number(n), do: thousands(trunc(n))
  defp thousands(_), do: "0"

  defp pct(n) when is_number(n), do: :erlang.float_to_binary(n * 1.0, decimals: 1)
  defp pct(_), do: "0.0"

  defp period_label(:rolling), do: "last 12 months"
  defp period_label({:year, year}), do: to_string(year)

  defp period_btn(true), do: "tc-btn tc-btn-sm tc-btn-primary"
  defp period_btn(false), do: "tc-btn tc-btn-sm"
end
