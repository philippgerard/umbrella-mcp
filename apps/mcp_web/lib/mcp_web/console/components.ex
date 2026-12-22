defmodule McpWeb.Console.Components do
  @moduledoc "Shared Console UI: the terminal shell (header / sidebar / footer) + formatting helpers."
  use Phoenix.Component
  alias Phoenix.LiveView.JS

  # Sidebar navigation — numbered like a TUI; keys 0-9 + utility keys also switch
  # (see app.js KEYMAP). The ten digits cover the operational pages; the
  # project/observability/config pages — personas [a], patterns [p], inspector
  # [i], requests [r], LLM [l], security [e], settings [s] — live in the utility
  # area at the bottom (with [~] system and [q] exit).
  @nav [
    {"1", :home, "overview", "/"},
    {"2", :connections, "connections", "/connections"},
    {"3", :tools, "tools", "/tools"},
    {"4", :approvals, "approvals", "/approvals"},
    {"5", :automation, "automation", "/automation"},
    {"6", :tasks, "tasks", "/tasks"},
    {"7", :triggers, "triggers", "/triggers"},
    {"8", :documents, "documents", "/documents"},
    {"9", :crm, "crm", "/crm"},
    {"0", :data_sources, "data sources", "/data-sources"}
  ]

  attr :active, :atom, default: nil
  attr :path, :string, default: "~/", doc: "route shown in the header, e.g. ~/overview"
  attr :flash, :map, default: %{}, doc: "the page's flash; rendered once by the shell"
  slot :inner_block, required: true

  def console_layout(assigns) do
    assigns =
      assigns
      |> assign(nav: @nav)
      |> assign(pending: pending_count())
      |> assign(owner: owner_label())
      |> assign(host: public_host())
      |> assign(version: version())
      |> assign(status: system_status())

    ~H"""
    <div id="tc-shell" class="console tc-shell" data-theme="light">
      <header class="tc-header">
        <div class="tc-header-left">
          <button
            id="tc-navigation-toggle"
            type="button"
            class="tc-burger"
            phx-click={
              JS.toggle_class("drawer-open", to: "#tc-shell")
              |> JS.toggle_attribute(
                {"aria-expanded", "false", "true"},
                to: "#tc-navigation-toggle"
              )
            }
            aria-label="Toggle navigation"
            aria-controls="tc-side"
            aria-expanded="false"
          >
            ☰
          </button>
          <.link
            :if={@pending > 0}
            navigate="/approvals"
            class="tc-pending-badge"
            aria-label={"#{@pending} pending approvals"}
          >
            {@pending}
          </.link>
          <span class="tc-live"></span>
          <a href="/" class="tc-wordmark">mcp-console</a>
          <span class="tc-ver">{@version}</span>
          <span class="tc-path">{@path}</span>
        </div>
        <div class="tc-header-right">
          <span>{@owner}</span>
          <span class="tc-host">{@host}</span>
          <span class={["tc-status", status_class(@status.state)]}>
            <span :if={@status.issues == []} class="tc-status-up">● {status_word(@status.state)}</span>
            <.link
              :if={@status.issues != []}
              navigate={hd(@status.issues).href}
              class="tc-status-up"
              title={Enum.map_join(@status.issues, " · ", & &1.label)}
            >
              ● {status_word(@status.state)}
            </.link>
            <span class="tc-status-down">○ LINK LOST · reconnecting</span>
          </span>
          <span class="tc-clock" id="mcp-clock" phx-update="ignore"></span>
        </div>
      </header>

      <div
        class="tc-backdrop"
        phx-click={close_navigation()}
        aria-hidden="true"
      >
      </div>

      <div class="tc-body">
        <aside class="tc-side" id="tc-side">
          <div class="tc-side-label">
            <span>NAVIGATION</span>
            <button
              type="button"
              class="tc-drawer-close"
              phx-click={close_navigation() |> JS.focus(to: "#tc-navigation-toggle")}
              aria-label="Close navigation"
            >
              ×
            </button>
          </div>
          <nav class="tc-nav-list">
            <.nav_item
              :for={{key, id, label, href} <- @nav}
              key={key}
              label={label}
              href={href}
              active={@active == id}
              badge={if(id == :approvals and @pending > 0, do: @pending)}
            />
          </nav>

          <div class="tc-side-spacer"></div>
          <.nav_item key="a" label="personas" href="/personas" active={@active == :personas} />
          <.nav_item key="p" label="patterns" href="/patterns" active={@active == :patterns} />
          <.nav_item key="i" label="inspector" href="/inspector" active={@active == :inspector} />
          <.nav_item key="r" label="requests" href="/requests" active={@active == :requests} />
          <.nav_item key="l" label="llm" href="/llm" active={@active == :llm} />
          <.nav_item key="e" label="security" href="/security" active={@active == :security} />
          <.nav_item key="s" label="settings" href="/settings" active={@active == :settings} />
          <a href="/oban" class="tc-nav"><span class="k">[j]</span>jobs</a>
          <a href="/dashboard" class="tc-nav"><span class="k">[~]</span>system</a>
          <form method="post" action="/logout" id="tc-exit-form" class="mt-1">
            <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
            <button class="tc-exit" type="submit" data-confirm="Exit session?">[q] exit session</button>
          </form>
        </aside>

        <main class="tc-main">
          <div class="tc-main-inner">
            <h1 class="sr-only">mcp-console — {page_heading(@active, @nav)}</h1>
            <.console_flash flash={@flash} />
            {render_slot(@inner_block)}
          </div>
        </main>
      </div>

      <footer class="tc-footer">
        <span><span class="k">0-9·a·p·i·r·l·e·s</span> switch</span>
        <span><span class="k">/</span> filter tools</span>
        <span><span class="k">enter</span> select</span>
        <span><span class="k">q</span> exit</span>
        <span class="tail">phoenix framework · umbrella-mcp</span>
      </footer>
    </div>
    """
  end

  defp close_navigation do
    JS.remove_class("drawer-open", to: "#tc-shell")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#tc-navigation-toggle")
  end

  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :href, :string, required: true
  attr :active, :boolean, default: false
  attr :badge, :any, default: nil

  def nav_item(assigns) do
    ~H"""
    <div :if={@active} class="tc-nav is-active" aria-current="page">
      <span class="bar">▍</span><span class="k">[{@key}]</span>{@label}
    </div>
    <.link
      :if={!@active}
      navigate={@href}
      class="tc-nav"
      phx-click={JS.remove_class("drawer-open", to: "#tc-shell")}
    >
      <span class="k">[{@key}]</span>{@label}
      <span :if={@badge} class="pending">{@badge}</span>
    </.link>
    """
  end

  @doc "Terminal command prompt line shown at the top of each page."
  attr :path, :string, required: true
  attr :cmd, :string, required: true

  def prompt(assigns) do
    ~H"""
    <div class="tc-prompt">
      <span class="u">owner@mcp</span>:<span class="p">{@path}</span>$
      <span class="cmd">{@cmd}</span><span class="tc-cursor"></span>
    </div>
    """
  end

  @doc "A `# comment` note line."
  slot :inner_block, required: true

  def cmd_note(assigns) do
    ~H"""
    <p class="tc-note"># {render_slot(@inner_block)}</p>
    """
  end

  attr :class, :string, default: nil
  slot :inner_block, required: true

  def section_title(assigns) do
    ~H"""
    <h2 class={["tc-h2", @class]}>{render_slot(@inner_block)}</h2>
    """
  end

  attr :flash, :map, required: true

  def console_flash(assigns) do
    ~H"""
    <div :if={@flash["error"]} class="tc-flash tc-flash-error" role="alert">
      <span>{@flash["error"]}</span>
      <button
        type="button"
        class="tc-flash-x"
        aria-label="dismiss"
        phx-click={JS.push("lv:clear-flash", value: %{key: "error"})}
      >
        [x]
      </button>
    </div>
    <div :if={@flash["info"]} class="tc-flash tc-flash-info" role="status" aria-live="polite">
      <span>{@flash["info"]}</span>
      <button
        type="button"
        class="tc-flash-x"
        aria-label="dismiss"
        phx-click={JS.push("lv:clear-flash", value: %{key: "info"})}
      >
        [x]
      </button>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :sub, :string, default: nil
  attr :tone, :string, default: nil, doc: "nil | \"green\" | \"amber\" | \"red\" | \"dim\""
  attr :size, :string, default: nil, doc: "nil | \"sm\""

  def stat(assigns) do
    ~H"""
    <div class="tc-stat">
      <div class="tc-stat-label">{@label}</div>
      <div class={["tc-stat-value", @size, @tone]}>{@value}</div>
      <div :if={@sub} class="tc-stat-sub">› {@sub}</div>
    </div>
    """
  end

  attr :scopes, :list, required: true

  def scope_chips(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-center gap-1 align-middle">
      <span :if={@scopes == []} class="faint" style="font-size:11px">none</span>
      <span :for={s <- @scopes} class={["tc-chip", scope_class(s)]}>{s}</span>
    </span>
    """
  end

  @doc """
  The scope vocabulary as a grouped checkbox picker: one row per context (the
  prefix before ":"), contexts sorted alphabetically — a muted mono context
  label ("health/") followed by that context's scope checkboxes as chips.
  Rows wrap on narrow screens. Values submit as full scopes under `name`.
  """
  attr :scopes, :list, required: true, doc: "the scope vocabulary to offer"
  attr :checked, :list, default: [], doc: "scopes rendered pre-checked"
  attr :name, :string, default: "scopes[]", doc: "checkbox input name"
  attr :class, :string, default: nil

  def scope_picker(assigns) do
    assigns = assign(assigns, :groups, scope_groups(assigns.scopes))

    ~H"""
    <div class={["flex flex-col gap-y-2", @class]}>
      <div :for={{ctx, scopes} <- @groups} class="flex flex-wrap items-center gap-x-4 gap-y-1">
        <span class="mono faint text-[11px] min-w-[80px]">{ctx}/</span>
        <label :for={s <- scopes} class="tc-checkline" style="font-size:12px">
          <input type="checkbox" name={@name} value={s} checked={s in @checked} class="tc-check" />
          <span class={["tc-chip sm", scope_class(s)]}>{scope_suffix(s)}</span>
        </label>
      </div>
    </div>
    """
  end

  # "health:read" groups under "health"; a scope with no ":" is its own group.
  defp scope_groups(scopes) do
    scopes
    |> Enum.group_by(fn s -> s |> String.split(":", parts: 2) |> hd() end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  # The chip shows just ":read" — the row's context label already carries the prefix.
  defp scope_suffix(s) do
    case String.split(s, ":", parts: 2) do
      [_ctx, rest] -> ":" <> rest
      [only] -> only
    end
  end

  @doc "Maps a scope to its chip tone: trade (red), write (amber), read (grey). Purely presentational — grant-time sensitivity is `Mcp.Auth.Config.sensitive_scope?/1`."
  def scope_class(scope) do
    cond do
      String.ends_with?(scope, ":trade") or String.ends_with?(scope, ":send") -> "tc-chip-trade"
      String.ends_with?(scope, ":write") -> "tc-chip-write"
      true -> "tc-chip-read"
    end
  end

  # ── header values ───────────────────────────────────────────────────────────

  defp owner_label do
    owner = safe(fn -> Mcp.Auth.Config.owner_username() end, "owner")
    "#{owner}@mcp"
  end

  defp public_host do
    url = safe(fn -> Application.get_env(:mcp, :public_url) end, nil)

    case url && URI.parse(url).host do
      host when is_binary(host) -> host
      _ -> "mcp.local"
    end
  end

  # The header version. In a release, the git short-sha + build time baked in by the
  # `gitinfo` Docker stage (answers "is my latest push live?"); in dev/test those files
  # are absent, so fall back to the mix app version.
  defp version do
    case read_stamp("/app/gitsha") do
      sha when is_binary(sha) and sha != "" and sha != "unknown" ->
        case read_stamp("/app/builttime") do
          built when is_binary(built) and built != "" -> "#{sha} · #{built}"
          _ -> sha
        end

      _ ->
        app_vsn()
    end
  end

  # Only ever called with the two literal paths above (no user input), so the
  # Traversal flag on File.read is a false positive.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_stamp(path) do
    case File.read(path) do
      {:ok, s} -> String.trim(s)
      _ -> nil
    end
  end

  defp app_vsn do
    case Application.spec(:mcp_web, :vsn) do
      vsn when is_list(vsn) -> "v#{vsn}"
      _ -> "v0"
    end
  end

  defp pending_count do
    safe(fn -> Mcp.Approvals.pending_count() end, 0)
  end

  # Real system health for the header pill (Mcp.Console aggregates the cheap
  # per-context probes and is itself crash-safe; the outer safe/2 is a final guard
  # so the shell never fails to render on a health-probe error).
  defp system_status do
    safe(fn -> Mcp.Console.system_status() end, %{state: :operational, issues: []})
  end

  defp status_class(:degraded), do: "st-degraded"
  defp status_class(:fault), do: "st-fault"
  defp status_class(_), do: nil

  defp status_word(:degraded), do: "DEGRADED"
  defp status_word(:fault), do: "FAULT"
  defp status_word(_), do: "OPERATIONAL"

  # The current page's human label (for the screen-reader <h1>), from the nav
  # list — requests/security/settings sit in the utility area, not @nav, so
  # they are special-cased.
  defp page_heading(:personas, _nav), do: "personas"
  defp page_heading(:inspector, _nav), do: "inspector"
  defp page_heading(:patterns, _nav), do: "patterns"
  defp page_heading(:requests, _nav), do: "requests"
  defp page_heading(:llm, _nav), do: "llm"
  defp page_heading(:security, _nav), do: "security"
  defp page_heading(:settings, _nav), do: "settings"

  defp page_heading(active, nav) do
    Enum.find_value(nav, "console", fn {_k, id, label, _href} -> if id == active, do: label end)
  end

  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    _, _ -> default
  end

  # ── time formatting ─────────────────────────────────────────────────────────

  @doc "A unix timestamp as a short relative string (e.g. \"in 42m\", \"3h ago\")."
  def rel_time(nil), do: "—"

  def rel_time(unix) when is_integer(unix) do
    diff = unix - System.system_time(:second)
    mag = abs(diff)

    text =
      cond do
        mag < 60 -> "#{mag}s"
        mag < 3600 -> "#{div(mag, 60)}m"
        mag < 86_400 -> "#{div(mag, 3600)}h"
        true -> "#{div(mag, 86_400)}d"
      end

    if diff >= 0, do: "in #{text}", else: "#{text} ago"
  end

  def abs_time(nil), do: "—"

  def abs_time(unix) when is_integer(unix) do
    case DateTime.from_unix(unix) do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
      _ -> "—"
    end
  end

  @doc """
  A SQLite datetime string (`"2026-07-12 14:30:00"`, assumed UTC when unzoned) as a
  short relative string via `rel_time/1`. `nil_label` is the empty/nil rendering —
  an argument because the callers legitimately differ ("never" for a last-fired
  time, "—" for an absent timestamp). Falls back to the raw string if unparseable.

  Hoisted from the identical `ts/1` copies that had drifted between tasks_live,
  triggers_live, and documents_live.
  """
  def rel_time_sqlite(nil, nil_label), do: nil_label

  def rel_time_sqlite(s, _nil_label) when is_binary(s) do
    iso = String.replace(s, " ", "T")
    iso = if String.contains?(iso, "Z") or String.contains?(iso, "+"), do: iso, else: iso <> "Z"

    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> rel_time(DateTime.to_unix(dt))
      _ -> s
    end
  end

  @doc """
  Pluralize a count noun: `pluralize(1, "task")` is "task", `pluralize(3, "task")` is "tasks".
  """
  def pluralize(1, noun), do: noun
  def pluralize(_n, noun), do: noun <> "s"

  @doc """
  The de-emphasis class for a run/fire outcome status: ok is green, error is red
  (via the `.console .red` class rather than an inline style), everything else dim.
  Collapses the former `status_class/1` + `status_style/1` pair.
  """
  def run_status_class("ok"), do: "green"
  def run_status_class("error"), do: "red"
  def run_status_class(_), do: "dim"
end
