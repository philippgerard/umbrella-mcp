defmodule Mcp.Insights.Patterns do
  @moduledoc """
  Persistence for cross-domain insight pattern candidates.

  This module does not discover patterns. It stores scan runs and upserts the
  candidates a discovery pass emits, while keeping machine evidence state
  separate from the owner's preference.
  """

  alias Mcp.Insights.{PatternLedger, ScanRequests}
  alias Mcp.Repos.Insights, as: Repo

  @evidence_states ~w(tentative recurring robust weakened)
  @owner_preferences ~w(new following dismissed)
  @default_algorithm_version "patterns-v1"
  @console_sorts ~w(newest strongest coverage sample_size)

  @doc """
  Persist one discovery scan and upsert its candidates.

  `run_attrs` and `candidates` use string keys. Each candidate should provide
  `"pattern_type"`, `"factor_key"`, `"outcome_key"`, and optionally
  `"lag_days"`, `"source_key"`, `"window_from"`, `"window_to"`,
  `"evidence_state"`, `"evidence"`, `"summary"`, and `"fingerprint"`.

  If `"fingerprint"` is omitted, it is computed from the stable identity fields:
  pattern type, factor, outcome, lag, and source. Evidence payload changes never
  change the fingerprint.

  A successful run with `"complete_scan" => true` is treated as a complete view
  of currently active patterns. Previously active candidates absent from the
  current fingerprint set are marked `weakened`; partial/failed runs never
  weaken unseen candidates.
  """
  @spec upsert_scan_results(map(), [map()]) :: {:ok, map()} | {:error, String.t()}
  def upsert_scan_results(%{} = run_attrs, candidates) when is_list(candidates) do
    now = now_ms()

    Repo.transaction(
      fn ->
        with {:ok, normalized} <- normalize_candidates(candidates),
             {:ok, run} <- insert_run(run_attrs, length(normalized), now) do
          rows = Enum.map(normalized, &upsert_candidate(&1, run["id"], now))
          weakened = weaken_unseen_for_complete_scan(run_attrs, run, normalized, now)
          %{"run" => run, "candidates" => rows, "weakened" => weakened}
        else
          {:error, msg} -> Repo.rollback(msg)
        end
      end,
      mode: :immediate
    )
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, msg} when is_binary(msg) -> {:error, msg}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  def upsert_scan_results(_run_attrs, _candidates),
    do: {:error, "run_attrs must be a map and candidates must be a list"}

  @doc "Alias for `upsert_scan_results/2`."
  def record_scan(run_attrs, candidates), do: upsert_scan_results(run_attrs, candidates)

  @doc "Persist a v2 terminal run, immutable evidence, and any safe canonical transitions."
  def record_scan_results(run_attrs, candidates, evaluations \\ []),
    do: PatternLedger.record(run_attrs, candidates, evaluations)

  @doc "Queue a durable pattern scan receipt."
  def request_scan(params \\ %{}, opts \\ []), do: ScanRequests.request(params, opts)

  @doc "Fetch a durable scan request by public scan id or internal id."
  def get_scan(id), do: ScanRequests.get(id)

  @doc "Fetch a public scan-status result by public scan id."
  def scan_status(public_id), do: ScanRequests.status(public_id)

  @doc "Fetch one terminal run with bounded source aggregates."
  def get_run(id), do: PatternLedger.get_run(id)

  @doc "List bounded terminal run history."
  def list_runs(opts \\ []), do: PatternLedger.list_runs(opts)

  @doc "Fetch the latest terminal run."
  def latest_run(opts \\ []), do: PatternLedger.latest_run(opts)

  @doc "List bounded immutable evidence for a terminal run."
  def list_run_evidence(run_id, opts \\ []), do: PatternLedger.list_evidence(run_id, opts)

  @doc """
  Read a bounded page of aggregate evidence for a canonical Console run.

  Options accept `:limit` (default/max 25) and a nonnegative integer `:offset`.
  The count and evidence page share a read transaction. Unknown and
  noncanonical run ids return `{:error, :not_found}`.
  """
  @spec run_diagnostics(integer(), keyword()) :: map() | {:error, :not_found}
  def run_diagnostics(run_id, opts \\ []), do: PatternLedger.run_diagnostics(run_id, opts)

  @doc """
  One bounded, internally consistent snapshot for the Console Trust Ledger.

  Options are a keyword list (atom keys) or map (atom/string keys). Supported
  values are `limit` (max 50), opaque `cursor`, `evidence_state`,
  `owner_preference`, `include_dismissed`, `query`, and `sort` (`newest`,
  `strongest`, `coverage`, or `sample_size`). Sort/filter values may be atoms or
  strings.
  """
  @spec console_snapshot(keyword() | map()) :: map()
  def console_snapshot(opts \\ []) do
    opts = normalize_console_opts(opts)

    {:ok, snapshot} =
      Repo.transaction(fn ->
        {patterns, total, next_cursor, revision, cursor_stale?} = console_page(opts)

        %{
          "latest_run" => PatternLedger.latest_run(scan_kind: "canonical"),
          "scan" => ScanRequests.latest(scan_kind: "canonical") |> ScanRequests.public_status(),
          "recent_diagnostic_runs" => PatternLedger.list_runs(scan_kind: "diagnostic", limit: 5),
          "stats" => stats(),
          "patterns" => enrich_console_candidates(patterns),
          "matching_total" => total,
          "next_cursor" => next_cursor,
          "revision" => revision,
          "cursor_stale" => cursor_stale?
        }
      end)

    snapshot
  end

  @doc "Console-friendly counts by evidence state and owner preference."
  @spec stats() :: map()
  def stats do
    total =
      case Repo.query!("SELECT COUNT(*) FROM pattern_candidates", []) do
        %{rows: [[count]]} -> count
      end

    by_evidence_state =
      "SELECT evidence_state, COUNT(*) FROM pattern_candidates GROUP BY evidence_state"
      |> Repo.query!([])
      |> count_map()

    by_owner_preference =
      "SELECT owner_preference, COUNT(*) FROM pattern_candidates GROUP BY owner_preference"
      |> Repo.query!([])
      |> count_map()

    active =
      case Repo.query!(
             "SELECT COUNT(*) FROM pattern_candidates WHERE evidence_state <> 'weakened'",
             []
           ) do
        %{rows: [[count]]} -> count
      end

    new_count = Map.get(by_owner_preference, "new", 0)
    dismissed = Map.get(by_owner_preference, "dismissed", 0)

    %{
      "total" => total,
      "active" => active,
      "new" => new_count,
      "dismissed" => dismissed,
      "by_evidence_state" => seed_counts(@evidence_states, by_evidence_state),
      "by_owner_preference" => seed_counts(@owner_preferences, by_owner_preference)
    }
  end

  @doc """
  List candidates newest-first.

  Options may include `:limit`, `:evidence_state`, `:owner_preference`, and
  `:include_dismissed` (defaults to true).
  """
  @spec list_candidates(keyword()) :: [map()]
  def list_candidates(opts \\ []) when is_list(opts) do
    limit = opts |> Keyword.get(:limit, 50) |> clamp_limit()

    {where, params} =
      {[], []}
      |> add_filter("evidence_state = ?", Keyword.get(opts, :evidence_state), @evidence_states)
      |> add_filter(
        "owner_preference = ?",
        Keyword.get(opts, :owner_preference),
        @owner_preferences
      )
      |> maybe_hide_dismissed(Keyword.get(opts, :include_dismissed, true))

    sql = """
    SELECT * FROM pattern_candidates
    #{where_sql(where)}
    ORDER BY last_seen DESC, id DESC
    LIMIT ?
    """

    Repo.query!(sql, params ++ [limit])
    |> rows_to_maps()
    |> Enum.map(&decode_candidate/1)
  end

  @doc "Fetch a candidate by integer id or fingerprint."
  @spec get_candidate(integer() | String.t()) :: map() | nil
  def get_candidate(id) when is_integer(id) do
    "SELECT * FROM pattern_candidates WHERE id = ?"
    |> Repo.query!([id])
    |> one_map()
    |> decode_candidate()
  end

  def get_candidate(fingerprint) when is_binary(fingerprint) do
    "SELECT * FROM pattern_candidates WHERE fingerprint = ?"
    |> Repo.query!([fingerprint])
    |> one_map()
    |> decode_candidate()
  end

  @doc "Set the owner's preference (`new`, `following`, or `dismissed`) without changing evidence state."
  @spec set_preference(integer() | String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def set_preference(id_or_fingerprint, preference),
    do: set_preference(id_or_fingerprint, preference, [])

  @doc "Optimistic preference update; pass `expected_updated_at` to reject a stale Console edit."
  @spec set_preference(integer() | String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def set_preference(id_or_fingerprint, preference, opts)
      when preference in @owner_preferences and is_list(opts) do
    now = now_ms()
    {field, value} = lookup_field(id_or_fingerprint)
    expected = Keyword.get(opts, :expected_updated_at)

    {sql, params} =
      if is_integer(expected) do
        {
          "UPDATE pattern_candidates SET owner_preference = ?, updated_at = ? WHERE #{field} = ? AND updated_at = ?",
          [preference, max(now, expected + 1), value, expected]
        }
      else
        {
          "UPDATE pattern_candidates SET owner_preference = ?, updated_at = ? WHERE #{field} = ?",
          [preference, now, value]
        }
      end

    %{num_rows: changed} = Repo.query!(sql, params)

    case {changed, get_candidate(id_or_fingerprint)} do
      {0, nil} ->
        {:error, "pattern candidate not found"}

      {0, _row} when is_integer(expected) ->
        {:error, "pattern candidate changed; refresh and retry"}

      {_changed, row} when is_map(row) ->
        {:ok, row}
    end
  end

  def set_preference(_id_or_fingerprint, preference, _opts),
    do:
      {:error,
       "unknown owner_preference: #{preference} (one of #{Enum.join(@owner_preferences, ", ")})"}

  @doc "Stamp a candidate as notified at the current time."
  @spec mark_notified(integer() | String.t()) :: {:ok, map()} | {:error, String.t()}
  def mark_notified(id_or_fingerprint) do
    now = now_ms()
    {field, value} = lookup_field(id_or_fingerprint)

    Repo.query!(
      "UPDATE pattern_candidates SET last_notified = ?, updated_at = ? WHERE #{field} = ?",
      [now, now, value]
    )

    case get_candidate(id_or_fingerprint) do
      nil -> {:error, "pattern candidate not found"}
      row -> {:ok, row}
    end
  end

  defp insert_run(attrs, candidate_count, now) do
    started = int(attrs["scan_started_at"] || attrs["started_at"] || now, now)
    completed = int(attrs["scan_completed_at"] || attrs["completed_at"] || now, now)
    status = string(attrs["status"] || "completed")
    algorithm = string(attrs["algorithm_version"] || @default_algorithm_version)
    metadata = attrs["metadata"] || %{}

    with :ok <- validate_member(status, ~w(completed partial failed), "status") do
      %{
        rows: [[id]]
      } =
        Repo.query!(
          """
          INSERT INTO pattern_runs
          (scan_started_at, scan_completed_at, status, window_from, window_to, algorithm_version,
           candidate_count, metadata, inserted_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          RETURNING id
          """,
          [
            started,
            completed,
            status,
            nullable_string(attrs["window_from"] || attrs["from"]),
            nullable_string(attrs["window_to"] || attrs["to"]),
            algorithm,
            candidate_count,
            encode_json(metadata),
            now,
            now
          ]
        )

      {:ok, get_run!(id)}
    end
  end

  defp get_run!(id) do
    "SELECT * FROM pattern_runs WHERE id = ?"
    |> Repo.query!([id])
    |> one_map()
    |> decode_run()
  end

  defp normalize_candidates(candidates) do
    candidates
    |> Enum.reduce_while({:ok, []}, fn candidate, {:ok, acc} ->
      case normalize_candidate(candidate) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp normalize_candidate(%{} = candidate) do
    pattern_type = required_string(candidate, "pattern_type")
    factor_key = required_string(candidate, "factor_key")
    outcome_key = required_string(candidate, "outcome_key")
    lag_days = int(candidate["lag_days"], 0)
    evidence_state = string(candidate["evidence_state"] || "tentative")

    with :ok <- require_value(pattern_type, "pattern_type"),
         :ok <- require_value(factor_key, "factor_key"),
         :ok <- require_value(outcome_key, "outcome_key"),
         :ok <- validate_member(evidence_state, @evidence_states, "evidence_state") do
      source_key = nullable_string(candidate["source_key"])

      identity = %{
        "pattern_type" => pattern_type,
        "factor_key" => factor_key,
        "outcome_key" => outcome_key,
        "lag_days" => lag_days,
        "source_key" => source_key
      }

      evidence = candidate["evidence"] || Map.drop(candidate, ["fingerprint", "summary"])
      summary = candidate["summary"] || default_summary(candidate, evidence_state)

      {:ok,
       %{
         "fingerprint" => nullable_string(candidate["fingerprint"]) || fingerprint(identity),
         "pattern_type" => pattern_type,
         "factor_key" => factor_key,
         "outcome_key" => outcome_key,
         "lag_days" => lag_days,
         "source_key" => source_key,
         "window_from" => nullable_string(candidate["window_from"]),
         "window_to" => nullable_string(candidate["window_to"]),
         "evidence_state" => evidence_state,
         "current_evidence" => evidence,
         "current_summary" => summary
       }}
    end
  end

  defp normalize_candidate(_candidate), do: {:error, "candidate must be a map"}

  defp upsert_candidate(candidate, run_id, now) do
    case get_candidate(candidate["fingerprint"]) do
      nil -> insert_candidate(candidate, run_id, now)
      existing -> update_candidate(existing, candidate, run_id, now)
    end
  end

  defp insert_candidate(candidate, run_id, now) do
    history = [
      %{
        "at" => now,
        "event" => "first_seen",
        "evidence_state" => candidate["evidence_state"],
        "summary" => candidate["current_summary"]
      }
    ]

    Repo.query!(
      """
      INSERT INTO pattern_candidates
      (fingerprint, first_run_id, last_run_id, pattern_type, factor_key, outcome_key, lag_days,
       source_key, window_from, window_to, evidence_state, owner_preference, first_seen, last_seen,
       last_changed, current_evidence, current_summary, prior_summary, history, inserted_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'new', ?, ?, ?, ?, ?, NULL, ?, ?, ?)
      """,
      [
        candidate["fingerprint"],
        run_id,
        run_id,
        candidate["pattern_type"],
        candidate["factor_key"],
        candidate["outcome_key"],
        candidate["lag_days"],
        candidate["source_key"],
        candidate["window_from"],
        candidate["window_to"],
        candidate["evidence_state"],
        now,
        now,
        now,
        encode_json(candidate["current_evidence"]),
        encode_json(candidate["current_summary"]),
        encode_json(history),
        now,
        now
      ]
    )

    get_candidate(candidate["fingerprint"])
  end

  defp update_candidate(existing, candidate, run_id, now) do
    prior_summary = existing["current_summary"]

    changed? =
      candidate["evidence_state"] != existing["evidence_state"] or
        candidate["current_summary"] != prior_summary

    last_changed = if changed?, do: now, else: existing["last_changed"]

    history =
      existing["history"]
      |> append_history(%{
        "at" => now,
        "event" => if(changed?, do: "changed", else: "seen"),
        "from_evidence_state" => existing["evidence_state"],
        "to_evidence_state" => candidate["evidence_state"],
        "summary" => candidate["current_summary"]
      })

    Repo.query!(
      """
      UPDATE pattern_candidates
      SET last_run_id = ?, window_from = ?, window_to = ?, evidence_state = ?, last_seen = ?,
          last_changed = ?, current_evidence = ?, current_summary = ?, prior_summary = ?,
          history = ?, updated_at = ?
      WHERE fingerprint = ?
      """,
      [
        run_id,
        candidate["window_from"],
        candidate["window_to"],
        candidate["evidence_state"],
        now,
        last_changed,
        encode_json(candidate["current_evidence"]),
        encode_json(candidate["current_summary"]),
        if(changed?,
          do: encode_json(prior_summary),
          else: existing["prior_summary"] && encode_json(existing["prior_summary"])
        ),
        encode_json(history),
        now,
        candidate["fingerprint"]
      ]
    )

    get_candidate(candidate["fingerprint"])
  end

  defp weaken_unseen_for_complete_scan(run_attrs, run, normalized, now) do
    if complete_scan?(run_attrs) and run["status"] == "completed" do
      normalized
      |> Enum.map(& &1["fingerprint"])
      |> weaken_unseen(run["id"], now)
    else
      []
    end
  end

  defp weaken_unseen(fingerprints, run_id, now) do
    rows =
      active_unseen_candidates(fingerprints)
      |> Enum.map(&decode_candidate/1)

    Enum.map(rows, fn row ->
      summary = Map.put(row["current_summary"] || %{}, "evidence_state", "weakened")

      history =
        append_history(row["history"], %{
          "at" => now,
          "event" => "weakened_unseen",
          "from_evidence_state" => row["evidence_state"],
          "to_evidence_state" => "weakened",
          "summary" => summary
        })

      Repo.query!(
        """
        UPDATE pattern_candidates
        SET last_run_id = ?, evidence_state = 'weakened', last_changed = ?,
            current_summary = ?, prior_summary = ?, history = ?, updated_at = ?
        WHERE id = ?
        """,
        [
          run_id,
          now,
          encode_json(summary),
          encode_json(row["current_summary"]),
          encode_json(history),
          now,
          row["id"]
        ]
      )

      get_candidate(row["id"])
    end)
  end

  defp active_unseen_candidates([]) do
    Repo.query!(
      """
      SELECT * FROM pattern_candidates
      WHERE evidence_state <> 'weakened'
      ORDER BY last_seen DESC, id DESC
      """,
      []
    )
    |> rows_to_maps()
  end

  defp active_unseen_candidates(fingerprints) do
    placeholders = fingerprints |> Enum.map(fn _ -> "?" end) |> Enum.join(", ")

    Repo.query!(
      """
      SELECT * FROM pattern_candidates
      WHERE evidence_state <> 'weakened' AND fingerprint NOT IN (#{placeholders})
      ORDER BY last_seen DESC, id DESC
      """,
      fingerprints
    )
    |> rows_to_maps()
  end

  defp default_summary(candidate, evidence_state) do
    candidate
    |> Map.take(~w(signal n effect_size pearson_r spearman_r lag_days window_from window_to))
    |> Map.put("evidence_state", evidence_state)
  end

  defp append_history(history, event) do
    history
    |> List.wrap()
    |> Kernel.++([event])
    |> Enum.take(-25)
  end

  defp add_filter({where, params}, _sql, nil, _allowed), do: {where, params}

  defp add_filter({where, params}, sql, value, allowed) do
    value = to_string(value)
    validate_in!(value, allowed, "filter")
    {[sql | where], params ++ [value]}
  end

  defp maybe_hide_dismissed({where, params}, true), do: {where, params}

  defp maybe_hide_dismissed({where, params}, _),
    do: {["owner_preference <> ?" | where], params ++ ["dismissed"]}

  defp where_sql([]), do: ""
  defp where_sql(where), do: "WHERE " <> (where |> Enum.reverse() |> Enum.join(" AND "))

  defp console_page(opts) do
    limit = opts |> Keyword.get(:limit, 50) |> clamp_console_limit()
    {offset, cursor_revision} = opts |> Keyword.get(:cursor) |> decode_cursor()
    sort = opts |> Keyword.get(:sort, "newest") |> to_string()
    validate_in!(sort, @console_sorts, "sort")

    {where, params} =
      {[], []}
      |> add_filter("evidence_state = ?", Keyword.get(opts, :evidence_state), @evidence_states)
      |> add_filter(
        "owner_preference = ?",
        Keyword.get(opts, :owner_preference),
        @owner_preferences
      )
      |> maybe_hide_dismissed(Keyword.get(opts, :include_dismissed, true))
      |> add_query_filter(Keyword.get(opts, :query))

    where_sql = where_sql(where)

    revision = candidate_revision()

    %{rows: [[total]]} =
      Repo.query!("SELECT COUNT(*) FROM pattern_candidates #{where_sql}", params)

    stale? = is_binary(cursor_revision) and cursor_revision != revision

    rows =
      if stale? do
        []
      else
        Repo.query!(
          """
          SELECT * FROM pattern_candidates
          #{where_sql}
          ORDER BY #{console_order(sort)}
          LIMIT ? OFFSET ?
          """,
          params ++ [limit, offset]
        )
        |> rows_to_maps()
        |> Enum.map(&decode_candidate/1)
      end

    next =
      if not stale? and offset + length(rows) < total,
        do: encode_cursor(revision, offset + length(rows)),
        else: nil

    {rows, total, next, revision, stale?}
  end

  defp enrich_console_candidates(candidates) do
    evidence_ids =
      Enum.flat_map(candidates, &[&1["canonical_evidence_id"], &1["latest_evidence_id"]])

    evidence = PatternLedger.evidence_by_ids(evidence_ids)
    runs = PatternLedger.runs_by_ids(Enum.map(candidates, & &1["canonical_run_id"]))

    Enum.map(candidates, fn candidate ->
      checked = candidate["last_checked"] || candidate["last_seen"]

      candidate
      |> Map.put(
        "canonical_evidence",
        Map.get(evidence, candidate["canonical_evidence_id"])
      )
      |> Map.put("latest_evidence", Map.get(evidence, candidate["latest_evidence_id"]))
      |> Map.put(
        "canonical_run",
        runs |> Map.get(candidate["canonical_run_id"]) |> compact_canonical_run()
      )
      |> Map.put("freshness", %{
        "last_checked" => checked,
        "last_confirmed" => candidate["last_seen"],
        "age_days" => age_days(checked)
      })
    end)
  end

  defp compact_canonical_run(nil), do: nil

  defp compact_canonical_run(run) do
    Map.take(run, [
      "id",
      "scan_id",
      "scan_kind",
      "status",
      "authoritative",
      "algorithm_version",
      "evidence_model_version",
      "scan_completed_at",
      "window_from",
      "window_to",
      "readiness",
      "warnings"
    ])
  end

  defp add_query_filter({where, params}, nil), do: {where, params}
  defp add_query_filter({where, params}, ""), do: {where, params}

  defp add_query_filter({where, params}, query) do
    query = query |> to_string() |> String.slice(0, 100)
    like = "%#{escape_like(query)}%"

    {
      [
        "(factor_key LIKE ? ESCAPE '\\' OR outcome_key LIKE ? ESCAPE '\\' OR current_summary LIKE ? ESCAPE '\\')"
        | where
      ],
      params ++ [like, like, like]
    }
  end

  defp console_order("newest"), do: "last_seen DESC, id DESC"

  defp console_order("strongest") do
    "CASE evidence_state WHEN 'robust' THEN 4 WHEN 'recurring' THEN 3 WHEN 'tentative' THEN 2 ELSE 1 END DESC, last_seen DESC, id DESC"
  end

  defp console_order("coverage") do
    "COALESCE(CAST(json_extract(current_evidence, '$.coverage') AS REAL), 0) DESC, last_seen DESC, id DESC"
  end

  defp console_order("sample_size") do
    "COALESCE(CAST(json_extract(current_evidence, '$.n') AS INTEGER), 0) DESC, last_seen DESC, id DESC"
  end

  defp normalize_console_opts(opts) when is_list(opts), do: normalize_option_values(opts)

  defp normalize_console_opts(%{} = opts) do
    opts
    |> Enum.reduce([], fn {key, value}, acc ->
      case console_option_key(key) do
        nil -> acc
        atom -> [{atom, value} | acc]
      end
    end)
    |> normalize_option_values()
  end

  defp normalize_console_opts(_opts), do: []

  defp normalize_option_values(opts) do
    Enum.map(opts, fn
      {key, value} when key in [:sort, :evidence_state, :owner_preference] and is_atom(value) ->
        {key, Atom.to_string(value)}

      pair ->
        pair
    end)
  end

  defp console_option_key(key) when is_atom(key),
    do:
      if(key in ~w(limit cursor evidence_state owner_preference include_dismissed query sort)a,
        do: key
      )

  defp console_option_key(key) when is_binary(key) do
    case key do
      "limit" -> :limit
      "cursor" -> :cursor
      "evidence_state" -> :evidence_state
      "owner_preference" -> :owner_preference
      "include_dismissed" -> :include_dismissed
      "query" -> :query
      "sort" -> :sort
      _ -> nil
    end
  end

  defp candidate_revision do
    %{rows: [[revision]]} =
      Repo.query!("SELECT revision FROM pattern_ledger_state WHERE id = 1", [])

    Integer.to_string(revision)
  end

  defp encode_cursor(revision, offset),
    do: "#{revision}|#{offset}" |> Base.url_encode64(padding: false)

  defp decode_cursor(nil), do: {0, nil}

  defp decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, decoded} <- Base.url_decode64(cursor, padding: false),
         [revision, offset_text] <- String.split(decoded, "|", parts: 2),
         {offset, ""} when offset >= 0 <- Integer.parse(offset_text) do
      {offset, revision}
    else
      _ -> {0, "invalid"}
    end
  end

  defp decode_cursor(_cursor), do: {0, "invalid"}

  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp age_days(nil), do: nil
  defp age_days(at), do: max(div(now_ms() - at, 86_400_000), 0)

  defp rows_to_maps(%{rows: rows, columns: cols}) do
    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end

  defp count_map(%{rows: rows}) do
    Map.new(rows, fn [key, count] -> {key, count} end)
  end

  defp seed_counts(keys, counts) do
    Map.new(keys, fn key -> {key, Map.get(counts, key, 0)} end)
  end

  defp one_map(%{rows: [], columns: _cols}), do: nil
  defp one_map(%{rows: [row | _], columns: cols}), do: cols |> Enum.zip(row) |> Map.new()

  defp decode_run(nil), do: nil

  defp decode_run(row) do
    row
    |> Map.update!("metadata", &decode_json/1)
  end

  defp decode_candidate(nil), do: nil

  defp decode_candidate(row) do
    row
    |> Map.update!("current_evidence", &decode_json/1)
    |> Map.update!("current_summary", &decode_json/1)
    |> Map.update!("prior_summary", fn
      nil -> nil
      json -> decode_json(json)
    end)
    |> Map.update!("history", &decode_json/1)
    |> Map.update("readiness", %{}, &decode_json/1)
  end

  defp lookup_field(id) when is_integer(id), do: {"id", id}
  defp lookup_field(fingerprint) when is_binary(fingerprint), do: {"fingerprint", fingerprint}

  defp required_string(map, key), do: string(map[key] || map[String.replace(key, "_key", "")])

  defp require_value(nil, key), do: {:error, "#{key} is required"}
  defp require_value("", key), do: {:error, "#{key} is required"}
  defp require_value(_value, _key), do: :ok

  defp validate_member(value, allowed, field) do
    if value in allowed do
      :ok
    else
      {:error, "unknown #{field}: #{value} (one of #{Enum.join(allowed, ", ")})"}
    end
  end

  defp validate_in!(value, allowed, field) do
    unless value in allowed do
      raise ArgumentError, "unknown #{field}: #{value} (one of #{Enum.join(allowed, ", ")})"
    end
  end

  defp fingerprint(identity) do
    :crypto.hash(:sha256, canonical_json(identity))
    |> Base.encode16(case: :lower)
  end

  defp canonical_json(value), do: Jason.encode!(sort_json(value))
  defp encode_json(value), do: Jason.encode!(sort_json(value || %{}))
  defp decode_json(json) when is_binary(json), do: Jason.decode!(json)

  defp sort_json(%{} = map) do
    map
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} -> {to_string(key), sort_json(value)} end)
    |> Map.new()
  end

  defp sort_json(list) when is_list(list), do: Enum.map(list, &sort_json/1)
  defp sort_json(value), do: value

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, 200)
  defp clamp_limit(_limit), do: 50

  defp clamp_console_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, 50)
  defp clamp_console_limit(_limit), do: 50

  defp nullable_string(nil), do: nil
  defp nullable_string(value) when is_binary(value), do: if(value == "", do: nil, else: value)
  defp nullable_string(value), do: to_string(value)

  defp string(nil), do: nil
  defp string(value) when is_binary(value), do: value
  defp string(value), do: to_string(value)

  defp int(value, _default) when is_integer(value), do: value

  defp int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> default
    end
  end

  defp int(_value, default), do: default

  defp complete_scan?(%{"complete_scan" => true}), do: true
  defp complete_scan?(%{"complete_scan" => "true"}), do: true
  defp complete_scan?(_attrs), do: false

  defp now_ms, do: System.system_time(:millisecond)
end
