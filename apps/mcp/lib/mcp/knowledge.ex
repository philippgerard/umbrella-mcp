defmodule Mcp.Knowledge do
  @moduledoc """
  Federated search across the owner's knowledge corpora behind one call. Internal
  (always available, local SQLite): zettel `notes`, zettel `docs`, `logbook`
  entries (FTS, across all agents), and `crm` (personal-CRM contact notes +
  interaction summaries). External (opt-in): `web` via Kagi, included only when
  requested AND a Kagi key is configured.

  Each corpus is searched and ranked independently and returned under its own key —
  there is NO cross-source relevance ranking (the corpora are not comparable), so
  the caller sees provenance explicitly. This is the federation the architecture
  plan gated Knowledge/Search on; without it the tool would be a thin wrapper.

  Logbook hits also carry their `agent` and, when a later entry corrected them,
  `corrected` ("full" | "partial") plus `corrected_by` (the later entry ids).
  Fully corrected hits rank behind every other logbook match; none is filtered out.
  """

  @internal_scopes ~w(notes docs logbook crm)
  @web_scope "web"
  @vault_scope "vault"
  @valid_scopes [@web_scope, @vault_scope | @internal_scopes]
  @snippet_max 240

  @note "Federated across the owner's internal knowledge (zettel notes + docs, logbook, " <>
          "crm), the documents vault when this connection holds vault:read, and, when " <>
          "scoped `web`, Kagi. Each corpus is ranked independently — no cross-source " <>
          "ranking; use the per-source `results`."

  @doc """
  Search `query` across the requested corpora. Opts (string keys): `scopes` (subset
  of #{inspect(@valid_scopes)}; default internal + vault-when-granted), `limit` (per
  corpus, default 10, max 50), `agent` (optional logbook filter; unset = all agents),
  `granted_scopes` (the CONNECTION's OAuth scopes — the vault corpus is
  SCOPE-GATED: it runs only when they include \"vault:read\", because document
  text is a higher-sensitivity corpus than knowledge:read alone implies; absent
  granted_scopes fail closed).
  """
  def search(query, opts \\ %{}) when is_binary(query) do
    granted = opts["granted_scopes"]
    scopes = normalize_scopes(opts["scopes"], granted)
    limit = clamp(opts["limit"], 10, 50)
    agent = opts["agent"]

    results = Map.new(scopes, fn scope -> {scope, run(scope, query, limit, agent, granted)} end)

    %{"query" => query, "scopes" => scopes, "results" => results, "note" => @note}
  end

  # Default to the internal corpora ONLY when scopes is genuinely unspecified
  # (nil / []) — plus the vault when the connection holds vault:read. A
  # non-empty list of unknown scopes filters to [] and searches nothing —
  # never silently widen a typo'd narrow request into a full search.
  defp normalize_scopes(nil, granted), do: default_scopes(granted)
  defp normalize_scopes([], granted), do: default_scopes(granted)

  defp normalize_scopes(list, _granted) when is_list(list),
    do: list |> Enum.filter(&(&1 in @valid_scopes)) |> Enum.uniq()

  defp normalize_scopes(_, granted), do: default_scopes(granted)

  defp default_scopes(granted) do
    if vault_granted?(granted), do: @internal_scopes ++ [@vault_scope], else: @internal_scopes
  end

  defp vault_granted?(granted) when is_list(granted), do: "vault:read" in granted
  defp vault_granted?(_), do: false

  # ── per-corpus runners ────────────────────────────────────────────────────────

  defp run("notes", query, limit, _agent, _granted) do
    Mcp.Zettel.search_notes(query, nil, limit)
    |> Enum.map(fn n ->
      result("notes", "note ##{n["id"]}", n["content"], n["id"], n["created_at"])
    end)
    |> ok()
  end

  defp run("docs", query, limit, _agent, _granted) do
    Mcp.Zettel.search_docs(query, limit)
    |> Enum.map(fn d ->
      result("docs", d["key"], d["content"], d["key"], d["created_at"])
    end)
    |> ok()
  end

  defp run("logbook", query, limit, agent, _granted) do
    entries =
      if is_binary(agent) and agent != "",
        do: Mcp.Logbook.search(agent, query, limit),
        else: Mcp.Logbook.search_all(query, limit)

    # `search/3` is agent-scoped and omits the agent, so the filter value is the
    # provenance; `search_all/2` carries it per row. The correction flag travels
    # with the hit: `corrected` plus the ids of the later, correcting entries.
    entries
    |> Enum.map(fn e ->
      result("logbook", e["log_date"], e["content"], e["id"], e["created_at"])
      |> maybe_put("agent", e["agent"] || agent)
      |> maybe_put("corrected", e["corrected"])
      |> maybe_put("corrected_by", corrected_by_ids(e["corrected_by"]))
    end)
    |> ok()
  end

  # CRM hits carry the type ("note" | "interaction") in both the title and the
  # ref (ids are per-table, so a bare id would be ambiguous across the two).
  defp run("crm", query, limit, _agent, _granted) do
    case Mcp.Crm.search(query, limit) do
      {:ok, rows} ->
        rows
        |> Enum.map(fn r ->
          result(
            "crm",
            "#{r["contact"]} (#{r["type"]})",
            r["text"],
            "#{r["type"]}:#{r["id"]}",
            r["date"]
          )
        end)
        |> ok()

      {:error, msg} ->
        %{status: "error", error: to_string(msg)}
    end
  end

  # SCOPE-GATED: document text is more sensitive than the other corpora, so
  # the vault runs only for connections that hold vault:read themselves —
  # knowledge:read alone must not widen into lab reports and contracts.
  defp run("vault", query, limit, _agent, granted) do
    if vault_granted?(granted) do
      case Mcp.Documents.search_knowledge(query, limit) do
        {:ok, rows} ->
          rows
          |> Enum.map(fn r ->
            title = if r["doctype"], do: "#{r["title"]} (#{r["doctype"]})", else: r["title"]

            result("vault", title, r["text"], r["ref"], r["date"])
            |> maybe_put("page_no", r["page_no"])
          end)
          |> ok()

        {:error, msg} ->
          %{status: "error", error: to_string(msg)}
      end
    else
      %{status: "unavailable", reason: "vault:read is not granted on this connection"}
    end
  end

  defp run("web", query, limit, _agent, _granted) do
    if web_configured?() do
      case Mcp.Kagi.search(%{"query" => query, "limit" => limit}) do
        {:ok, %{"data" => data}} when is_list(data) ->
          data
          |> Enum.filter(&is_binary(&1["url"]))
          |> Enum.map(fn r -> result("web", r["title"], r["snippet"], r["url"], nil) end)
          |> ok()

        {:ok, _other} ->
          ok([])

        {:error, msg} ->
          %{status: "error", error: to_string(msg)}
      end
    else
      %{status: "unavailable", reason: "Kagi web search not configured"}
    end
  end

  defp web_configured? do
    k = Application.get_env(:mcp, :kagi_api_key)
    is_binary(k) and k != ""
  end

  # ── shaping ─────────────────────────────────────────────────────────────────

  defp result(source, title, snippet, ref, ts) do
    %{
      "source" => source,
      "title" => title,
      "snippet" => snippet(snippet),
      "ref" => ref,
      "timestamp" => ts
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp snippet(nil), do: nil

  defp snippet(s) when is_binary(s) do
    s = String.trim(s)
    if String.length(s) > @snippet_max, do: String.slice(s, 0, @snippet_max) <> "…", else: s
  end

  defp snippet(other), do: other

  defp corrected_by_ids(nil), do: nil
  defp corrected_by_ids(links), do: Enum.map(links, & &1["id"])

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp ok(items), do: %{status: "ok", count: length(items), items: items}

  defp clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_, default, _max), do: default
end
