defmodule Mcp.Console do
  @moduledoc """
  Read models for the tailnet Console (§13a). Typed views over the Auth repo
  (OAuth clients + issued tokens) and the tool registry — never a generic table
  browser. A "connection" = an OAuth client plus its issued tokens; granted scopes
  live on the active access tokens (the call-time gate reads the token scope).
  """
  import Ecto.Query
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Auth.{AuthCode, Client, ServiceToken, Token}

  def now, do: System.system_time(:second)

  # ── system health (header badge) ────────────────────────────────────────────

  @doc """
  Aggregate operational health for the Console header badge, so the pill reflects
  the actual system rather than asserting a constant "OPERATIONAL". Read-only and
  cheap (a handful of counts over already-loaded contexts), and crash-SAFE: each
  probe is independently rescued, so a momentarily unavailable context degrades to
  "no issue reported" rather than taking down the shell chrome on every page.

  Returns `%{state, issues}`:
    * `state` — `:operational` (no issue), `:degraded` (a fixable problem), or
      `:fault` (a core capability is down, e.g. the secrets vault can't decrypt).
    * `issues` — `[%{label, href, fault}]`, fault-first, so the header can link the
      badge to the most severe affected page and title it with the full list.
  """
  def system_status do
    issues =
      [secrets_issue(), documents_issue(), triggers_issue(), data_sources_issue()]
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(& &1.fault, :desc)

    state =
      cond do
        Enum.any?(issues, & &1.fault) -> :fault
        issues != [] -> :degraded
        true -> :operational
      end

    %{state: state, issues: issues}
  end

  # A locked/misconfigured vault means encrypted secrets can't be read — a core
  # capability, so it reads as a fault, not a degradation.
  defp secrets_issue do
    if Mcp.Secrets.enabled?(),
      do: nil,
      else: %{label: "secrets vault locked", href: "/settings", fault: true}
  rescue
    _ -> nil
  end

  defp documents_issue do
    n = Mcp.Documents.stats() |> get_in(["by_status", "failed"]) || 0
    issue(n, "document", "failed OCR", "/documents")
  rescue
    _ -> nil
  end

  defp triggers_issue do
    issue(Mcp.Triggers.failing_count(), "trigger", "failing", "/triggers")
  rescue
    _ -> nil
  end

  defp data_sources_issue do
    n =
      Mcp.DataSources.groups()
      |> Enum.flat_map(& &1.sources)
      |> Enum.count(&(Map.get(&1, :token_expired) == true))

    issue(n, "data source", "need reauth", "/data-sources")
  rescue
    _ -> nil
  end

  defp issue(n, _noun, _tail, _href) when not is_integer(n) or n <= 0, do: nil

  defp issue(n, noun, tail, href) do
    plural = if n == 1, do: noun, else: noun <> "s"
    %{label: "#{n} #{plural} #{tail}", href: href, fault: false}
  end

  # ── operational overview (Home) ─────────────────────────────────────────────

  def overview do
    status = system_status()
    requests = safe(fn -> Mcp.RequestLog.summary() end, empty_request_summary())
    llm = safe(fn -> Mcp.Llm.Stats.current_month_totals() end, empty_llm_summary())

    %{
      owner: Mcp.Auth.Config.owner_username(),
      resource: Mcp.Auth.Config.resource(),
      status: status,
      runtime: runtime_summary(),
      storage: storage_summary(),
      requests: requests,
      llm: llm,
      tool_count: Mcp.Registry.count(),
      context_count: context_summary() |> length(),
      # Both credential kinds are "paired agents" behind one scope gate, so the
      # overview counts both; ACTIVE is a real last-hour usage pulse from the
      # request log (which spans OAuth + service-token traffic), not the count of
      # unexpired OAuth access tokens — those are so short-lived (1h TTL, rotated
      # on refresh) that an idle-but-healthy connection reads 0.
      client_count: Repo.aggregate(Client, :count, :client_id),
      service_token_count: Repo.aggregate(ServiceToken, :count, :id),
      active_60m_count: Mcp.RequestLog.active_clients(3_600)
    }
  end

  @doc "On-disk SQLite database/WAL file bytes and locally retained blob bytes."
  def storage_summary do
    databases =
      :mcp
      |> Application.get_env(:ecto_repos, [])
      |> Enum.map(&database_storage/1)
      |> Enum.sort_by(&{-&1.bytes, &1.name})

    documents = safe(fn -> Mcp.Documents.storage_stats() end, %{files: 0, bytes: 0})
    food_photos = safe(fn -> Mcp.Food.storage_stats() end, %{files: 0, bytes: 0})
    database_bytes = Enum.sum(Enum.map(databases, & &1.database_bytes))
    wal_file_bytes = Enum.sum(Enum.map(databases, & &1.wal_file_bytes))
    nonempty_wal_files = Enum.count(databases, &(&1.wal_file_bytes > 0))
    sqlite_bytes = database_bytes + wal_file_bytes

    categories = [
      %{
        id: "sqlite-databases",
        label: "SQLite databases",
        bytes: database_bytes,
        count: length(databases)
      },
      %{
        id: "sqlite-wal",
        label: "WAL file bytes",
        bytes: wal_file_bytes,
        count: nonempty_wal_files
      },
      %{
        id: "documents",
        label: "vault originals",
        bytes: documents.bytes,
        count: documents.files
      },
      %{
        id: "food-photos",
        label: "local food photos",
        bytes: food_photos.bytes,
        count: food_photos.files
      }
    ]

    %{
      bytes: Enum.sum(Enum.map(categories, & &1.bytes)),
      database_bytes: database_bytes,
      wal_file_bytes: wal_file_bytes,
      sqlite_bytes: sqlite_bytes,
      databases: length(databases),
      nonempty_wal_files: nonempty_wal_files,
      blob_files: documents.files + food_photos.files,
      categories: categories,
      largest_databases: Enum.take(databases, 6)
    }
  end

  defp runtime_summary do
    {uptime_ms, _since_last_call} = :erlang.statistics(:wall_clock)

    %{
      uptime_seconds: div(uptime_ms, 1_000),
      memory_bytes: :erlang.memory(:total),
      elixir: System.version(),
      otp: :erlang.system_info(:otp_release) |> to_string(),
      schedulers: System.schedulers_online(),
      processes: :erlang.system_info(:process_count),
      process_limit: :erlang.system_info(:process_limit),
      ports: :erlang.system_info(:port_count),
      port_limit: :erlang.system_info(:port_limit),
      run_queue: :erlang.statistics(:run_queue),
      architecture: :erlang.system_info(:system_architecture) |> to_string()
    }
  end

  defp database_storage(repo) do
    {database_bytes, wal_file_bytes} =
      case repo.config()[:database] do
        path when is_binary(path) and path not in ["", ":memory:"] ->
          {file_bytes(path), file_bytes(path <> "-wal")}

        _ ->
          {0, 0}
      end

    %{
      name: database_name(repo),
      bytes: database_bytes + wal_file_bytes,
      database_bytes: database_bytes,
      wal_file_bytes: wal_file_bytes
    }
  rescue
    _ ->
      %{name: database_name(repo), bytes: 0, database_bytes: 0, wal_file_bytes: 0}
  end

  defp file_bytes(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> 0
    end
  end

  # Keep labels stable across dev/test/prod database paths and aligned with the
  # canonical filenames under /data. Most repos follow their module name; these
  # two retain the standalone stores they adopted.
  defp database_name(Mcp.Repos.Auth), do: "oauth"
  defp database_name(Mcp.Repos.Food), do: "foodlog"

  defp database_name(repo) do
    repo |> Module.split() |> List.last() |> Macro.underscore()
  end

  defp empty_request_summary do
    %{
      window_seconds: 86_400,
      calls: 0,
      errors: 0,
      ok: 0,
      avg_duration_ms: 0,
      p95_duration_ms: 0,
      active_clients: 0,
      retained: 0,
      top_tools: [],
      buckets: []
    }
  end

  defp empty_llm_summary do
    today = Date.utc_today()

    %{
      month: "#{today.year}-#{today.month |> Integer.to_string() |> String.pad_leading(2, "0")}",
      cost_usd: 0.0,
      total_tokens: 0,
      calls: 0,
      contexts: []
    }
  end

  defp safe(fun, fallback) do
    fun.()
  rescue
    _ -> fallback
  catch
    _, _ -> fallback
  end

  @doc "Tool registry grouped by context (the leading dotted segment of each name)."
  def context_summary do
    tool_specs()
    |> Enum.group_by(& &1.context)
    |> Enum.map(fn {ctx, tools} ->
      %{
        context: ctx,
        tool_count: length(tools),
        scopes: tools |> Enum.flat_map(& &1.scopes) |> Enum.uniq() |> Enum.sort()
      }
    end)
    |> Enum.sort_by(& &1.context)
  end

  @doc "Every registered tool as %{name, context, scopes, description}."
  def tool_specs do
    Enum.map(Mcp.Registry.tools(), fn mod ->
      name = mod.name()

      %{
        name: name,
        context: name |> String.split(".") |> hd(),
        scopes: mod.scopes(),
        description: describe(mod)
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  # A tool's MCP description is its component `@moduledoc` (Anubis exposes it as
  # `__description__/0` — the exact text clients see in tools/list).
  defp describe(mod) do
    with true <- function_exported?(mod, :__description__, 0),
         doc when is_binary(doc) <- mod.__description__() do
      String.trim(doc)
    else
      _ -> nil
    end
  end

  # ── connections (C1) + tokens (C5) ──────────────────────────────────────────

  def connections do
    by_client = Enum.group_by(all_tokens(), & &1.client_id)

    Repo.all(from(c in Client, order_by: [desc: c.client_id_issued_at]))
    |> Enum.map(&build_connection(&1, Map.get(by_client, &1.client_id, [])))
  end

  def connection(client_id) do
    case Repo.get(Client, client_id) do
      nil -> nil
      c -> build_connection(c, Repo.all(from(t in Token, where: t.client_id == ^client_id)))
    end
  end

  @doc """
  Remove one connection: its OAuth client row plus all of its issued tokens and
  any outstanding authorization codes (the three tables are keyed by `client_id`,
  no FK cascade). Returns `%{clients, tokens, auth_codes}` deletion counts. This
  only revokes access — the owner's password-based Console session is unaffected.
  """
  def delete_connection(client_id) when is_binary(client_id) do
    {:ok, counts} =
      Repo.transaction(fn ->
        {codes, _} = Repo.delete_all(from(a in AuthCode, where: a.client_id == ^client_id))
        {tokens, _} = Repo.delete_all(from(t in Token, where: t.client_id == ^client_id))
        {clients, _} = Repo.delete_all(from(c in Client, where: c.client_id == ^client_id))
        %{clients: clients, tokens: tokens, auth_codes: codes}
      end)

    counts
  end

  @doc """
  Remove a selected set of connections (by client_id) plus their tokens and
  authorization codes, in one transaction. Returns `%{clients, tokens,
  auth_codes}` deletion counts. An empty list is a no-op.
  """
  def delete_connections(ids) when is_list(ids) do
    {:ok, counts} =
      Repo.transaction(fn ->
        {codes, _} = Repo.delete_all(from(a in AuthCode, where: a.client_id in ^ids))
        {tokens, _} = Repo.delete_all(from(t in Token, where: t.client_id in ^ids))
        {clients, _} = Repo.delete_all(from(c in Client, where: c.client_id in ^ids))
        %{clients: clients, tokens: tokens, auth_codes: codes}
      end)

    counts
  end

  @doc """
  Remove ALL connections: every OAuth client, issued token, and authorization
  code. Returns `%{clients, tokens, auth_codes}` deletion counts. Forces every
  agent/connector to re-pair; the Console session (password-based) is unaffected.
  """
  def delete_all_connections do
    {:ok, counts} =
      Repo.transaction(fn ->
        {codes, _} = Repo.delete_all(AuthCode)
        {tokens, _} = Repo.delete_all(Token)
        {clients, _} = Repo.delete_all(Client)
        %{clients: clients, tokens: tokens, auth_codes: codes}
      end)

    counts
  end

  @doc """
  Set a connection's granted scopes to `scopes` (intersected with the supported
  set, §10.0). Updates every NON-REVOKED token of the client, so the change is
  immediate — the call-time gate and `tools/list` read the active access token's
  scope — and durable, because the refresh grant copies `scope` forward across
  rotations (there is no separate consent record; the latest token IS the grant).
  Returns `{:ok, %{tokens_updated: n, scopes: [...]}}`. This is incremental
  authorization performed by the owner via the Console; ADDING a sensitive scope
  is passkey-gated by the caller, de-escalation is not.
  """
  def set_connection_scopes(client_id, scopes) when is_binary(client_id) and is_list(scopes) do
    kept = normalize_scopes(scopes)

    {count, _} =
      from(t in Token, where: t.client_id == ^client_id and t.revoked == false)
      |> Repo.update_all(set: [scope: Enum.join(kept, " ")])

    {:ok, %{tokens_updated: count, scopes: kept}}
  end

  @doc """
  Atomically replace a connection's scopes only if its effective live grant still
  equals `previous_scopes`. The comparison and write share an IMMEDIATE Auth-repo
  transaction, so a direct edit or approval based on an older grant cannot
  overwrite a newer Console edit or token rotation. Returns the same success shape as
  `set_connection_scopes/2`, `{:error, :drift}` when the grant changed, or
  `{:error, :not_found}` when the OAuth client was removed.
  """
  def set_connection_scopes_if_current(client_id, previous_scopes, scopes)
      when is_binary(client_id) and is_list(previous_scopes) and is_list(scopes) do
    expected = normalize_scopes(previous_scopes)
    kept = normalize_scopes(scopes)

    Repo.transaction(
      fn ->
        if Repo.get(Client, client_id) do
          tokens =
            Repo.all(from(t in Token, where: t.client_id == ^client_id and t.revoked == false))

          actual =
            tokens
            |> Enum.filter(&(access_active?(&1) or refresh_active?(&1)))
            |> Enum.flat_map(&scope_list/1)
            |> normalize_scopes()

          if actual == expected do
            {count, _} =
              from(t in Token, where: t.client_id == ^client_id and t.revoked == false)
              |> Repo.update_all(set: [scope: Enum.join(kept, " ")])

            %{tokens_updated: count, scopes: kept}
          else
            Repo.rollback(:drift)
          end
        else
          Repo.rollback(:not_found)
        end
      end,
      mode: :immediate
    )
  end

  defp build_connection(client, tokens) do
    active = Enum.filter(tokens, &access_active?/1)

    # "Granted scopes" = the connection's effective grant: every non-revoked token
    # that is still usable OR refreshable — NOT only the access token that happens
    # to be unexpired right now. Otherwise an idle connection (access expired but
    # refresh still valid) shows 0 scopes even though it holds them — the next
    # refresh re-mints an access token carrying exactly these scopes.
    granted =
      Enum.filter(tokens, fn t -> not t.revoked and (access_active?(t) or refresh_active?(t)) end)

    %{
      client_id: client.client_id,
      client_name: client.client_name || "(unnamed)",
      redirect_uris: split_uris(client.redirect_uris),
      issued_at: client.client_id_issued_at,
      scopes: granted |> Enum.flat_map(&scope_list/1) |> Enum.uniq() |> Enum.sort(),
      active_tokens: length(active),
      total_tokens: length(tokens),
      revoked_tokens: Enum.count(tokens, & &1.revoked),
      next_access_expiry: active |> Enum.map(& &1.access_expires_at) |> min_or_nil(),
      last_issued: tokens |> Enum.map(&token_issued/1) |> max_or_nil(),
      status: status(active, tokens),
      tokens: tokens |> Enum.map(&shape_token/1) |> Enum.sort_by(& &1.issued, :desc)
    }
  end

  defp shape_token(t) do
    %{
      id: t.id,
      scopes: scope_list(t),
      sub: t.sub,
      resource: t.resource,
      family_id: short(t.family_id),
      access_prefix: short(t.access_token_hash),
      access_expires_at: t.access_expires_at,
      refresh_expires_at: t.refresh_expires_at,
      revoked: t.revoked,
      access_active: access_active?(t),
      refresh_active: refresh_active?(t),
      issued: token_issued(t)
    }
  end

  defp status(active, tokens) do
    cond do
      active != [] -> :active
      Enum.any?(tokens, &(not &1.revoked)) -> :idle
      tokens != [] -> :revoked
      true -> :no_tokens
    end
  end

  # ── predicates / helpers ────────────────────────────────────────────────────

  def access_active?(%Token{} = t),
    do: not t.revoked and is_integer(t.access_expires_at) and t.access_expires_at > now()

  def refresh_active?(%Token{} = t),
    do: not t.revoked and is_integer(t.refresh_expires_at) and t.refresh_expires_at > now()

  defp all_tokens, do: Repo.all(Token)
  defp scope_list(%Token{scope: s}), do: scope_list(s)
  defp scope_list(s) when is_binary(s), do: String.split(s, " ", trim: true)
  defp scope_list(_), do: []

  defp normalize_scopes(scopes) do
    allowed = MapSet.new(Mcp.Auth.Config.scopes_supported())
    scopes |> Enum.filter(&MapSet.member?(allowed, &1)) |> Enum.uniq() |> Enum.sort()
  end

  defp token_issued(%Token{inserted_at: ts}) when not is_nil(ts), do: DateTime.to_unix(ts)
  defp token_issued(_), do: nil

  defp split_uris(nil), do: []
  defp split_uris(s), do: String.split(s, [" ", ","], trim: true)

  defp short(nil), do: nil
  defp short(s) when is_binary(s), do: String.slice(s, 0, 8)

  defp min_or_nil(list) do
    case Enum.reject(list, &is_nil/1) do
      [] -> nil
      l -> Enum.min(l)
    end
  end

  defp max_or_nil(list) do
    case Enum.reject(list, &is_nil/1) do
      [] -> nil
      l -> Enum.max(l)
    end
  end
end
