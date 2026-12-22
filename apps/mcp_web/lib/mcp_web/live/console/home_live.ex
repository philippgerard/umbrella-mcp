defmodule McpWeb.Console.HomeLive do
  @moduledoc "Console home — live operational overview of runtime, traffic, data and LLM usage."
  use McpWeb, :live_view
  import McpWeb.Console.Components

  # Request activity and runtime figures are live enough to be useful without
  # turning the owner overview into a monitoring poller.
  @refresh_ms 20_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)
    {:ok, assign(socket, page_title: "Overview", overview: Mcp.Console.overview())}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, assign(socket, overview: Mcp.Console.overview())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:home} path="~/overview" flash={@flash}>
      <.prompt path="~/overview" cmd="system stat --live" />
      <.cmd_note>
        operational snapshot · runtime, local data footprint, MCP traffic and internal LLM usage · refreshes every 20s
      </.cmd_note>

      <div id="overview-stats" class="tc-statgrid grid grid-cols-2 xl:grid-cols-4 mb-6">
        <.stat
          label="SERVER"
          value={status_short(@overview.status.state)}
          sub={"up #{uptime(@overview.runtime.uptime_seconds)} · #{human_bytes(@overview.runtime.memory_bytes)} BEAM"}
          tone={status_tone(@overview.status.state)}
          size="sm"
        />
        <.stat
          label="LOCAL_DATA"
          value={human_bytes(@overview.storage.bytes)}
          sub={"#{@overview.storage.databases} sqlite stores · #{@overview.storage.blob_files} blobs"}
          tone={zero_tone(@overview.storage.bytes)}
          size="sm"
        />
        <.stat
          label="REQUESTS_24H"
          value={compact_number(@overview.requests.calls)}
          sub={request_sub(@overview.requests)}
          tone={request_tone(@overview.requests)}
          size="sm"
        />
        <.stat
          label={"TOKENS_#{@overview.llm.month}"}
          value={compact_number(@overview.llm.total_tokens)}
          sub={"#{compact_number(@overview.llm.calls)} calls · $#{money(@overview.llm.cost_usd)}"}
          tone={zero_tone(@overview.llm.total_tokens)}
          size="sm"
        />
      </div>

      <div id="overview-panels" class="tc-overview-grid">
        <section
          id="overview-server"
          class="tc-card tc-overview-panel"
          aria-labelledby="overview-server-title"
        >
          <div class="tc-overview-panel-head">
            <div>
              <span class="tc-overview-kicker">SERVER</span>
              <h2 id="overview-server-title">beam_runtime</h2>
            </div>
            <span class={["tc-pill", status_pill(@overview.status.state)]}>
              {status_label(@overview.status.state)}
            </span>
          </div>

          <dl class="tc-overview-facts">
            <.overview_fact label="UPTIME">{uptime(@overview.runtime.uptime_seconds)}</.overview_fact>
            <.overview_fact label="BEAM MEMORY">
              {human_bytes(@overview.runtime.memory_bytes)}
            </.overview_fact>
            <.overview_fact label="RUNTIME">
              Elixir {@overview.runtime.elixir} · OTP {@overview.runtime.otp}
            </.overview_fact>
            <.overview_fact label="SCHEDULERS">{@overview.runtime.schedulers}</.overview_fact>
            <.overview_fact label="PROCESSES">
              {thousands(@overview.runtime.processes)}
              <span class="faint">/ {thousands(@overview.runtime.process_limit)}</span>
            </.overview_fact>
            <.overview_fact label="PORTS">
              {thousands(@overview.runtime.ports)}
              <span class="faint">/ {thousands(@overview.runtime.port_limit)}</span>
            </.overview_fact>
            <.overview_fact label="RUN QUEUE">{@overview.runtime.run_queue}</.overview_fact>
            <.overview_fact label="ARCHITECTURE">
              {@overview.runtime.architecture}
            </.overview_fact>
            <.overview_fact label="PAIRED CLIENTS">
              {@overview.client_count + @overview.service_token_count}
              <span class="faint">
                ({@overview.client_count} oauth · {@overview.service_token_count} token)
              </span>
            </.overview_fact>
            <.overview_fact label="ACTIVE 60M">{@overview.active_60m_count}</.overview_fact>
            <.overview_fact label="REGISTRY">
              {@overview.tool_count} tools · {@overview.context_count} contexts
            </.overview_fact>
            <.overview_fact label="RESOURCE" value_class="blue break-words">
              {@overview.resource}
            </.overview_fact>
          </dl>

          <div :if={@overview.status.issues != []} class="tc-overview-issues">
            <span>attention</span>
            <.link :for={issue <- @overview.status.issues} navigate={issue.href}>
              {issue.label} →
            </.link>
          </div>
        </section>

        <section
          id="overview-storage"
          class="tc-card tc-overview-panel"
          aria-labelledby="overview-storage-title"
        >
          <div class="tc-overview-panel-head">
            <div>
              <span class="tc-overview-kicker">DATA</span>
              <h2 id="overview-storage-title">local_footprint</h2>
            </div>
            <span class="faint text-[11px]">SQLite + retained local blobs</span>
          </div>

          <div class="tc-overview-volume-list">
            <div
              :for={category <- @overview.storage.categories}
              id={"overview-storage-#{category.id}"}
              class="tc-overview-volume"
            >
              <div class="tc-overview-volume-head">
                <span>{category.label}</span>
                <span>
                  <b>{human_bytes(category.bytes)}</b>
                  <span class="faint">· {storage_count(category)}</span>
                </span>
              </div>
              <div class="tc-overview-meter" aria-hidden="true">
                <span style={"width: #{share(category.bytes, @overview.storage.bytes)}%"}></span>
              </div>
            </div>
          </div>

          <div class="tc-overview-subhead">largest_sqlite_stores</div>
          <div class="tc-overview-mini-list">
            <div :for={database <- @overview.storage.largest_databases}>
              <span class="tc-overview-store-name green">{database.name}.db</span>
              <span class="tc-overview-store-bytes">
                <span data-storage-part="database">
                  {human_bytes(database.database_bytes)} db
                </span>
                <span data-storage-part="wal" class="faint">
                  · {human_bytes(database.wal_file_bytes)} wal file
                </span>
              </span>
            </div>
          </div>
        </section>

        <section
          id="overview-requests"
          class="tc-card tc-overview-panel"
          aria-labelledby="overview-requests-title"
        >
          <div class="tc-overview-panel-head">
            <div>
              <span class="tc-overview-kicker">TRAFFIC</span>
              <h2 id="overview-requests-title">mcp_requests_24h</h2>
            </div>
            <.link navigate="/requests" class="tc-overview-link">open log →</.link>
          </div>

          <div
            :if={@overview.requests.buckets != []}
            class="tc-traffic-bars"
            role="img"
            aria-label={traffic_label(@overview.requests)}
          >
            <span
              :for={bucket <- @overview.requests.buckets}
              class="tc-traffic-slot"
              title={traffic_bucket_title(bucket)}
              aria-hidden="true"
            >
              <span
                class={["tc-traffic-bar", bucket.calls == 0 && "empty"]}
                style={"height: #{bucket.height}%"}
              >
                <span
                  :if={bucket.errors > 0}
                  class="tc-traffic-errors"
                  style={"height: #{error_share(bucket)}%"}
                ></span>
              </span>
            </span>
          </div>

          <dl class="tc-overview-facts compact">
            <.overview_fact label="SUCCESS">{success_rate(@overview.requests)}</.overview_fact>
            <.overview_fact label="ERRORS" value_class={error_class(@overview.requests.errors)}>
              {@overview.requests.errors}
            </.overview_fact>
            <.overview_fact label="AVERAGE">{@overview.requests.avg_duration_ms} ms</.overview_fact>
            <.overview_fact label="P95">{@overview.requests.p95_duration_ms} ms</.overview_fact>
            <.overview_fact label="ACTIVE CLIENTS">
              {@overview.requests.active_clients}
            </.overview_fact>
            <.overview_fact label="RETAINED">{@overview.requests.retained} / 2,000</.overview_fact>
          </dl>

          <div class="tc-overview-subhead">top_tools_24h</div>
          <p :if={@overview.requests.top_tools == []} class="tc-overview-empty">
            ∅ no MCP requests in this window
          </p>
          <div :if={@overview.requests.top_tools != []} class="tc-overview-mini-list">
            <div :for={tool <- @overview.requests.top_tools}>
              <span class="blue break-words">{tool.tool}</span>
              <span>
                {tool.calls}
                <span :if={tool.errors > 0} class="red">· {tool.errors} err</span>
              </span>
            </div>
          </div>
        </section>

        <section
          id="overview-llm"
          class="tc-card tc-overview-panel"
          aria-labelledby="overview-llm-title"
        >
          <div class="tc-overview-panel-head">
            <div>
              <span class="tc-overview-kicker">LLM</span>
              <h2 id="overview-llm-title">usage_{@overview.llm.month}</h2>
            </div>
            <.link navigate="/llm" class="tc-overview-link">open ledger →</.link>
          </div>

          <div class="tc-overview-hero-metric">
            <span>{thousands(@overview.llm.total_tokens)}</span>
            <small>tokens in current UTC month</small>
          </div>

          <dl class="tc-overview-facts compact">
            <.overview_fact label="CALLS">{thousands(@overview.llm.calls)}</.overview_fact>
            <.overview_fact label="SPEND">${money(@overview.llm.cost_usd)}</.overview_fact>
            <.overview_fact label="TOKENS / CALL">
              {average_tokens(@overview.llm)}
            </.overview_fact>
            <.overview_fact label="LEDGER">metadata only</.overview_fact>
          </dl>

          <div class="tc-overview-subhead">top_contexts_{@overview.llm.month}</div>
          <p :if={@overview.llm.contexts == []} class="tc-overview-empty">
            ∅ no internal LLM calls this month
          </p>
          <div :if={@overview.llm.contexts != []} class="tc-overview-mini-list">
            <div :for={context <- @overview.llm.contexts}>
              <span class="green">{context.context}/</span>
              <span>
                {compact_number(context.total_tokens)} tok · {compact_number(context.calls)} calls
              </span>
            </div>
          </div>

          <p class="tc-overview-note">
            # internal gateway usage only · provider bodies are not retained in this ledger
          </p>
        </section>
      </div>
    </.console_layout>
    """
  end

  attr :label, :string, required: true
  attr :value_class, :string, default: nil
  slot :inner_block, required: true

  defp overview_fact(assigns) do
    ~H"""
    <div class="tc-overview-fact">
      <dt>{@label}</dt>
      <dd class={@value_class}>{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  defp status_short(:operational), do: "OK"
  defp status_short(:degraded), do: "DEGRADED"
  defp status_short(:fault), do: "FAULT"
  defp status_short(_), do: "UNKNOWN"

  defp status_label(:operational), do: "● operational"
  defp status_label(:degraded), do: "● degraded"
  defp status_label(:fault), do: "● fault"
  defp status_label(_), do: "○ unknown"

  defp status_tone(:operational), do: "green"
  defp status_tone(:degraded), do: "amber"
  defp status_tone(:fault), do: "red"
  defp status_tone(_), do: "dim"

  defp status_pill(:operational), do: "tc-pill-ok"
  defp status_pill(:degraded), do: "tc-pill-idle"
  defp status_pill(:fault), do: "tc-pill-err"
  defp status_pill(_), do: "tc-pill-off"

  defp zero_tone(0), do: "dim"
  defp zero_tone(_), do: nil

  defp request_tone(%{errors: errors}) when errors > 0, do: "amber"
  defp request_tone(%{calls: 0}), do: "dim"
  defp request_tone(_), do: nil

  defp request_sub(%{calls: 0}), do: "no calls in this window"

  defp request_sub(requests) do
    "#{success_rate(requests)} ok · p95 #{requests.p95_duration_ms}ms"
  end

  defp success_rate(%{calls: 0}), do: "—"

  defp success_rate(%{calls: calls, ok: ok}) do
    :erlang.float_to_binary(ok / calls * 100, decimals: 1) <> "%"
  end

  defp error_class(0), do: nil
  defp error_class(_), do: "red"

  defp traffic_label(requests) do
    "Hourly MCP request volume for the last 24 hours: #{requests.calls} calls, #{requests.errors} errors"
  end

  defp traffic_bucket_title(bucket), do: "#{bucket.calls} calls · #{bucket.errors} errors"

  defp error_share(%{calls: calls, errors: errors}) when calls > 0,
    do: max(round(errors / calls * 100), 12)

  defp error_share(_), do: 0

  defp share(_bytes, 0), do: 0
  defp share(0, _total), do: 0
  defp share(bytes, total), do: max(round(bytes / total * 100), 2)

  defp storage_count(%{id: "sqlite-databases", count: count}), do: "#{count} stores"
  defp storage_count(%{count: 1}), do: "1 file"
  defp storage_count(%{count: count}), do: "#{count} files"

  defp average_tokens(%{calls: 0}), do: "—"
  defp average_tokens(%{calls: calls, total_tokens: tokens}), do: thousands(div(tokens, calls))

  defp uptime(seconds) when is_integer(seconds) and seconds >= 86_400 do
    days = div(seconds, 86_400)
    hours = seconds |> rem(86_400) |> div(3_600)
    "#{days}d #{hours}h"
  end

  defp uptime(seconds) when is_integer(seconds) and seconds >= 3_600 do
    hours = div(seconds, 3_600)
    minutes = seconds |> rem(3_600) |> div(60)
    "#{hours}h #{minutes}m"
  end

  defp uptime(seconds) when is_integer(seconds) and seconds >= 60,
    do: "#{div(seconds, 60)}m"

  defp uptime(seconds) when is_integer(seconds) and seconds >= 0, do: "#{seconds}s"
  defp uptime(_), do: "—"

  defp human_bytes(bytes) when not is_integer(bytes) or bytes <= 0, do: "0 B"

  defp human_bytes(bytes) when bytes >= 1_073_741_824,
    do: decimal(bytes / 1_073_741_824) <> " GB"

  defp human_bytes(bytes) when bytes >= 1_048_576,
    do: decimal(bytes / 1_048_576) <> " MB"

  defp human_bytes(bytes) when bytes >= 1_024, do: decimal(bytes / 1_024) <> " KB"
  defp human_bytes(bytes), do: "#{bytes} B"

  defp decimal(number) when number >= 100, do: Integer.to_string(round(number))
  defp decimal(number), do: :erlang.float_to_binary(number * 1.0, decimals: 1)

  defp compact_number(number) when not is_integer(number) or number < 0, do: "0"

  defp compact_number(number) when number >= 1_000_000_000,
    do: compact(number, 1_000_000_000, "b")

  defp compact_number(number) when number >= 1_000_000, do: compact(number, 1_000_000, "m")
  defp compact_number(number) when number >= 10_000, do: compact(number, 1_000, "k")
  defp compact_number(number), do: thousands(number)

  defp compact(number, divisor, suffix), do: decimal(number / divisor) <> suffix

  defp money(number) when is_number(number),
    do: :erlang.float_to_binary(number * 1.0, decimals: 2)

  defp money(_), do: "0.00"

  defp thousands(number) when is_integer(number) and number < 0, do: "-" <> thousands(-number)

  defp thousands(number) when is_integer(number) do
    number
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp thousands(number) when is_number(number), do: thousands(trunc(number))
  defp thousands(_), do: "0"
end
