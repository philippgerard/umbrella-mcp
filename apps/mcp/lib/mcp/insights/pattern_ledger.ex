defmodule Mcp.Insights.PatternLedger do
  @moduledoc """
  Immutable scan evidence and the canonical projection for Patterns.

  Every terminal scan is retained. Diagnostic and non-ready scans can add run
  evidence, but only a ready, authoritative canonical scan may move the
  user-facing candidate projection. A v2 candidate is never robust on its first
  canonical observation, and an explicit comparable miss must recur at least 28
  days later (with no intervening hit) before a candidate is weakened.
  """

  alias Mcp.Repos.Insights, as: Repo

  @evidence_states ~w(tentative recurring robust weakened)
  @decisions ~w(hit comparable_miss contradiction not_evaluable)
  @scan_kinds ~w(canonical diagnostic legacy)
  @statuses ~w(completed partial failed)

  @doc "Persist a terminal scan and its immutable evidence."
  @spec record(map(), [map()], [map()]) :: {:ok, map()} | {:error, String.t()}
  def record(run_attrs, candidates, evaluations \\ [])

  def record(run_attrs, candidates, evaluations)
      when is_map(run_attrs) and is_list(candidates) and is_list(evaluations) do
    now = now_ms()

    Repo.transaction(
      fn ->
        with {:ok, run} <- insert_run(run_attrs, length(candidates), now),
             {:ok, entries} <- evidence_entries(candidates, evaluations) do
          {projected, evidence} = persist_entries(entries, run, now)
          insert_sources(run["id"], run_attrs, now)

          %{
            "run" => get_run(run["id"]),
            "candidates" => Enum.reverse(projected),
            "evidence" => Enum.reverse(evidence),
            "weakened" =>
              projected
              |> Enum.filter(&(&1["evidence_state"] == "weakened"))
              |> Enum.reverse()
          }
        else
          {:error, message} -> Repo.rollback(message)
        end
      end,
      mode: :immediate
    )
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _reason} -> {:error, "pattern scan could not be persisted"}
    end
  rescue
    _error -> {:error, "pattern scan could not be persisted"}
  end

  def record(_run_attrs, _candidates, _evaluations),
    do: {:error, "run_attrs must be a map; candidates and evaluations must be lists"}

  @doc "Fetch a terminal run by integer id with bounded source aggregates."
  @spec get_run(integer()) :: map() | nil
  def get_run(id) when is_integer(id) do
    Repo.query!(
      """
      SELECT r.*, q.public_id AS scan_id
      FROM pattern_runs r
      LEFT JOIN pattern_scan_requests q ON q.id = r.scan_request_id
      WHERE r.id = ? LIMIT 1
      """,
      [id]
    )
    |> one_map()
    |> decode_run()
    |> attach_sources()
  end

  @doc "Most recent terminal run, optionally restricted to a scan kind."
  @spec latest_run(keyword()) :: map() | nil
  def latest_run(opts \\ []) do
    {where, params} =
      case Keyword.get(opts, :scan_kind) do
        nil -> {"", []}
        kind when kind in @scan_kinds -> {"WHERE r.scan_kind = ?", [kind]}
        kind -> raise ArgumentError, "unknown scan_kind: #{kind}"
      end

    Repo.query!(
      """
      SELECT r.*, q.public_id AS scan_id
      FROM pattern_runs r
      LEFT JOIN pattern_scan_requests q ON q.id = r.scan_request_id
      #{where}
      ORDER BY r.scan_completed_at DESC, r.id DESC LIMIT 1
      """,
      params
    )
    |> one_map()
    |> decode_run()
    |> attach_sources()
  end

  @doc false
  def run_for_request(request_id) when is_integer(request_id) do
    Repo.query!(
      """
      SELECT r.*, q.public_id AS scan_id
      FROM pattern_runs r
      LEFT JOIN pattern_scan_requests q ON q.id = r.scan_request_id
      WHERE r.scan_request_id = ?
      ORDER BY r.scan_completed_at DESC, r.id DESC LIMIT 1
      """,
      [request_id]
    )
    |> one_map()
    |> decode_run()
    |> attach_sources()
  end

  @doc "List bounded terminal run history newest first."
  @spec list_runs(keyword()) :: [map()]
  def list_runs(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> clamp_limit(50, 20)

    {where, params} =
      case Keyword.get(opts, :scan_kind) do
        nil -> {"", []}
        kind when kind in @scan_kinds -> {"WHERE r.scan_kind = ?", [kind]}
        kind -> raise ArgumentError, "unknown scan_kind: #{kind}"
      end

    Repo.query!(
      """
      SELECT r.*, q.public_id AS scan_id
      FROM pattern_runs r
      LEFT JOIN pattern_scan_requests q ON q.id = r.scan_request_id
      #{where}
      ORDER BY r.scan_completed_at DESC, r.id DESC LIMIT ?
      """,
      params ++ [limit]
    )
    |> rows_to_maps()
    |> Enum.map(&decode_run/1)
    |> attach_sources_many()
  end

  @doc "List bounded immutable evidence for a run with optional limit and nonnegative offset."
  @spec list_evidence(integer(), keyword()) :: [map()]
  def list_evidence(run_id, opts \\ []) when is_integer(run_id) do
    limit = opts |> Keyword.get(:limit, 100) |> clamp_limit(500, 100)
    offset = opts |> Keyword.get(:offset, 0) |> nonnegative_offset!()

    Repo.query!(
      """
      SELECT * FROM pattern_evidence
      WHERE run_id = ?
      ORDER BY id ASC LIMIT ? OFFSET ?
      """,
      [run_id, limit, offset]
    )
    |> rows_to_maps()
    |> Enum.map(&decode_evidence/1)
  end

  @doc false
  @spec run_diagnostics(integer(), keyword()) :: map() | {:error, :not_found}
  def run_diagnostics(run_id, opts \\ []) when is_integer(run_id) do
    limit = opts |> Keyword.get(:limit, 25) |> clamp_limit(25, 25)
    offset = opts |> Keyword.get(:offset, 0) |> nonnegative_offset!()

    {:ok, result} =
      Repo.transaction(fn ->
        case get_run(run_id) do
          %{"scan_kind" => "canonical"} ->
            %{rows: [[total]]} =
              Repo.query!("SELECT COUNT(*) FROM pattern_evidence WHERE run_id = ?", [run_id])

            %{
              "run_id" => run_id,
              "evidence" => list_evidence(run_id, limit: limit, offset: offset),
              "total" => total,
              "offset" => offset,
              "limit" => limit
            }

          _ ->
            {:error, :not_found}
        end
      end)

    result
  end

  @doc "Fetch the evidence row currently explaining a projected candidate."
  def canonical_evidence(nil), do: nil

  def canonical_evidence(%{"canonical_evidence_id" => nil}), do: nil

  def canonical_evidence(%{"canonical_evidence_id" => id}) do
    Repo.query!("SELECT * FROM pattern_evidence WHERE id = ? LIMIT 1", [id])
    |> one_map()
    |> decode_evidence()
  end

  @doc "Fetch the latest canonical evaluation, which may be neutral or a miss."
  def latest_evidence(%{"latest_evidence_id" => nil}), do: nil

  def latest_evidence(%{"latest_evidence_id" => id}) do
    Repo.query!("SELECT * FROM pattern_evidence WHERE id = ? LIMIT 1", [id])
    |> one_map()
    |> decode_evidence()
  end

  @doc false
  def evidence_by_ids(ids) when is_list(ids) do
    ids = ids |> Enum.filter(&is_integer/1) |> Enum.uniq() |> Enum.take(100)

    if ids == [] do
      %{}
    else
      placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

      Repo.query!("SELECT * FROM pattern_evidence WHERE id IN (#{placeholders})", ids)
      |> rows_to_maps()
      |> Map.new(fn row ->
        decoded = decode_evidence(row)
        {decoded["id"], decoded}
      end)
    end
  end

  @doc false
  def runs_by_ids(ids) when is_list(ids) do
    ids = ids |> Enum.filter(&is_integer/1) |> Enum.uniq() |> Enum.take(50)

    if ids == [] do
      %{}
    else
      placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

      Repo.query!(
        """
        SELECT r.*, q.public_id AS scan_id
        FROM pattern_runs r
        LEFT JOIN pattern_scan_requests q ON q.id = r.scan_request_id
        WHERE r.id IN (#{placeholders})
        """,
        ids
      )
      |> rows_to_maps()
      |> Enum.map(&decode_run/1)
      |> attach_sources_many()
      |> Map.new(&{&1["id"], &1})
    end
  end

  @doc "Aggregate canonical evidence supplied to the v2 comparability gate."
  def prior_evidence do
    Repo.query!(
      """
      SELECT * FROM pattern_candidates
      WHERE evidence_model_version >= 2 AND semantic_fingerprint IS NOT NULL
      ORDER BY id ASC LIMIT 500
      """,
      []
    )
    |> rows_to_maps()
    |> Enum.map(&decode_candidate/1)
    |> Enum.reduce(%{}, fn candidate, acc ->
      evidence = candidate["current_evidence"] || %{}
      direction = evidence["direction"] || get_in(candidate, ["current_summary", "direction"])

      if is_binary(direction) do
        Map.put(acc, candidate["semantic_fingerprint"], %{
          "direction" => direction,
          "n" => evidence["n"] || 0,
          "coverage" => evidence["coverage"] || 0.0,
          "factor_sources" => List.wrap(evidence["factor_sources"]),
          "outcome_sources" => List.wrap(evidence["outcome_sources"])
        })
      else
        acc
      end
    end)
  end

  defp persist_entries(entries, run, now) do
    Enum.reduce(entries, {[], []}, fn entry, {projected, evidence_rows} ->
      case persist_entry(entry, run, now) do
        {nil, evidence} -> {projected, [evidence | evidence_rows]}
        {candidate, evidence} -> {[candidate | projected], [evidence | evidence_rows]}
      end
    end)
  end

  defp persist_entry(entry, run, now) do
    existing = find_candidate(entry)
    authoritative? = run["authoritative"] == true and run["scan_kind"] == "canonical"

    cond do
      not authoritative? ->
        evidence = insert_evidence(entry, existing && existing["id"], run, false, now)
        {nil, evidence}

      training_only_against_confirmed?(existing, entry, run) ->
        evidence = insert_evidence(entry, existing["id"], run, false, now)
        candidate = project_training_only(existing, evidence, run, now)
        {candidate, evidence}

      entry["decision"] == "hit" and is_map(entry["candidate"]) ->
        if direction_changed?(existing, entry) do
          persist_contradiction(entry, existing, run, now)
        else
          candidate = project_hit(existing, entry, run, now)
          evidence = insert_evidence(entry, candidate["id"], run, true, now)
          point_candidate(candidate["id"], evidence["id"], run["id"], now)
          {reload_candidate(candidate["id"]), evidence}
        end

      entry["decision"] == "comparable_miss" and is_map(existing) ->
        evidence = insert_evidence(entry, existing["id"], run, true, now)
        candidate = project_comparable_miss(existing, evidence, run, now)
        {candidate, evidence}

      entry["decision"] == "contradiction" and is_map(existing) ->
        persist_contradiction(entry, existing, run, now)

      true ->
        evidence = insert_evidence(entry, existing && existing["id"], run, true, now)

        candidate = if existing, do: project_neutral(existing, entry, evidence, run, now)
        {candidate, evidence}
    end
  end

  defp training_only_against_confirmed?(existing, entry, run) do
    run["evidence_model_version"] >= 2 and is_map(existing) and
      existing["evidence_state"] in ["recurring", "robust"] and
      entry["decision"] == "hit" and not direction_changed?(existing, entry) and
      get_in(entry, ["candidate", "evidence_state"]) == "tentative"
  end

  defp project_training_only(existing, evidence, run, now) do
    history =
      append_history(existing["history"], %{
        "at" => now,
        "event" => "training_only_inconclusive",
        "run_id" => run["id"],
        "from_evidence_state" => existing["evidence_state"],
        "to_evidence_state" => existing["evidence_state"]
      })

    Repo.query!(
      """
      UPDATE pattern_candidates
      SET last_run_id = ?, latest_evidence_id = ?, last_checked = ?, history = ?,
          readiness = ?, comparable_miss_count = 0, last_comparable_miss_at = NULL,
          last_comparable_miss_through = NULL, pending_direction = NULL,
          contradiction_count = 0, last_contradiction_at = NULL,
          last_contradiction_through = NULL, updated_at = ?
      WHERE id = ?
      """,
      [
        run["id"],
        evidence["id"],
        now,
        encode_json(history),
        encode_json(run["readiness"]),
        now,
        existing["id"]
      ]
    )

    reload_candidate(existing["id"])
  end

  defp project_neutral(existing, entry, evidence, run, now) do
    reason =
      get_in(entry, ["evidence", "reason"]) ||
        get_in(entry, ["evidence", "evaluation", "reason"])

    source_changed? =
      reason in ~w(factor_source_missing outcome_source_missing factor_source_changed outcome_source_changed)

    history =
      if source_changed? do
        append_history(existing["history"], %{
          "at" => now,
          "event" => "source_changed",
          "run_id" => run["id"],
          "reason" => reason,
          "from_evidence_state" => existing["evidence_state"],
          "to_evidence_state" => existing["evidence_state"]
        })
      else
        existing["history"]
      end

    Repo.query!(
      """
      UPDATE pattern_candidates
      SET last_run_id = ?, latest_evidence_id = ?, last_checked = ?, history = ?,
          readiness = ?, updated_at = ?
      WHERE id = ?
      """,
      [
        run["id"],
        evidence["id"],
        now,
        encode_json(history),
        encode_json(run["readiness"]),
        now,
        existing["id"]
      ]
    )

    if source_changed?, do: reload_candidate(existing["id"]), else: nil
  end

  defp project_hit(nil, entry, run, now) do
    candidate = entry["candidate"]
    desired_state = candidate["evidence_state"]

    evidence_state =
      if run["evidence_model_version"] >= 2 and desired_state == "robust",
        do: "recurring",
        else: desired_state

    confirmation_count = if evidence_state == "recurring", do: 1, else: 0
    confirmed_through = if confirmation_count == 1, do: run["window_to"], else: nil

    history = [
      %{
        "at" => now,
        "event" => "first_seen",
        "evidence_state" => evidence_state,
        "run_id" => run["id"],
        "summary" => candidate["current_summary"]
      }
    ]

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO pattern_candidates
          (fingerprint, semantic_fingerprint, first_run_id, last_run_id, canonical_run_id,
           pattern_type, factor_key, outcome_key, lag_days, source_key, window_from, window_to,
           evidence_state, owner_preference, first_seen, last_seen, last_checked, last_changed,
           current_evidence, current_summary, prior_summary, history, evidence_model_version,
           readiness, confirmation_count, confirmed_through, comparable_miss_count,
           contradiction_count, inserted_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'new', ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, 0, 0, ?, ?)
        RETURNING id
        """,
        [
          candidate["fingerprint"],
          entry["semantic_fingerprint"],
          run["id"],
          run["id"],
          run["id"],
          candidate["pattern_type"],
          candidate["factor_key"],
          candidate["outcome_key"],
          candidate["lag_days"],
          candidate["source_key"],
          candidate["window_from"],
          candidate["window_to"],
          evidence_state,
          now,
          now,
          now,
          now,
          encode_json(candidate["current_evidence"]),
          encode_json(Map.put(candidate["current_summary"], "evidence_state", evidence_state)),
          encode_json(history),
          run["evidence_model_version"],
          encode_json(run["readiness"]),
          confirmation_count,
          confirmed_through,
          now,
          now
        ]
      )

    reload_candidate(id)
  end

  defp project_hit(existing, entry, run, now) do
    candidate = entry["candidate"]

    {desired_state, confirmation_count, confirmed_through} =
      confirmation_transition(existing, candidate, run)

    prior_summary = existing["current_summary"]

    changed? =
      desired_state != existing["evidence_state"] or
        candidate["current_summary"] != prior_summary

    history_event =
      if existing["evidence_model_version"] < 2 and run["evidence_model_version"] >= 2,
        do: "legacy_requalified",
        else: if(changed?, do: "changed", else: "confirmed")

    history =
      append_history(existing["history"], %{
        "at" => now,
        "event" => history_event,
        "run_id" => run["id"],
        "from_evidence_state" => existing["evidence_state"],
        "to_evidence_state" => desired_state,
        "summary" => candidate["current_summary"]
      })

    Repo.query!(
      """
      UPDATE pattern_candidates
      SET fingerprint = ?, semantic_fingerprint = ?, pattern_type = ?, factor_key = ?,
          outcome_key = ?, lag_days = ?, source_key = ?, last_run_id = ?, canonical_run_id = ?,
          window_from = ?, window_to = ?, evidence_state = ?, last_seen = ?, last_checked = ?,
          last_changed = ?, current_evidence = ?, current_summary = ?, prior_summary = ?,
          history = ?, evidence_model_version = ?, readiness = ?, comparable_miss_count = 0,
          last_comparable_miss_at = NULL, last_comparable_miss_through = NULL,
          confirmation_count = ?, confirmed_through = ?, pending_direction = NULL,
          contradiction_count = 0, last_contradiction_at = NULL,
          last_contradiction_through = NULL, updated_at = ?
      WHERE id = ?
      """,
      [
        candidate["fingerprint"],
        entry["semantic_fingerprint"],
        candidate["pattern_type"],
        candidate["factor_key"],
        candidate["outcome_key"],
        candidate["lag_days"],
        candidate["source_key"],
        run["id"],
        run["id"],
        candidate["window_from"],
        candidate["window_to"],
        desired_state,
        now,
        now,
        if(changed?, do: now, else: existing["last_changed"]),
        encode_json(candidate["current_evidence"]),
        encode_json(Map.put(candidate["current_summary"], "evidence_state", desired_state)),
        if(changed?,
          do: encode_json(prior_summary),
          else: maybe_encode(existing["prior_summary"])
        ),
        encode_json(history),
        run["evidence_model_version"],
        encode_json(run["readiness"]),
        confirmation_count,
        confirmed_through,
        now,
        existing["id"]
      ]
    )

    reload_candidate(existing["id"])
  end

  defp project_comparable_miss(existing, evidence, run, now) do
    current_through = run["window_to"]
    previous_through = existing["last_comparable_miss_through"]
    previous_count = existing["comparable_miss_count"] || 0

    {count, miss_at, miss_through} =
      cond do
        previous_count == 0 or is_nil(previous_through) ->
          {1, now, current_through}

        separated_windows?(previous_through, current_through, 28) ->
          {previous_count + 1, now, current_through}

        true ->
          {previous_count, existing["last_comparable_miss_at"], previous_through}
      end

    weaken? = count >= 2 and existing["evidence_state"] != "weakened"
    evidence_state = if weaken?, do: "weakened", else: existing["evidence_state"]

    summary =
      if weaken?,
        do: Map.put(existing["current_summary"] || %{}, "evidence_state", "weakened"),
        else: existing["current_summary"] || %{}

    history =
      append_history(existing["history"], %{
        "at" => now,
        "event" => if(weaken?, do: "weakened_comparable_misses", else: "comparable_miss"),
        "run_id" => run["id"],
        "comparable_miss_count" => count,
        "from_evidence_state" => existing["evidence_state"],
        "to_evidence_state" => evidence_state
      })

    Repo.query!(
      """
      UPDATE pattern_candidates
      SET last_run_id = ?, latest_evidence_id = ?, last_checked = ?, evidence_state = ?,
          last_changed = ?, current_summary = ?, prior_summary = ?, history = ?,
          comparable_miss_count = ?, last_comparable_miss_at = ?, last_comparable_miss_through = ?,
          readiness = ?, updated_at = ?
      WHERE id = ?
      """,
      [
        run["id"],
        evidence["id"],
        now,
        evidence_state,
        if(weaken?, do: now, else: existing["last_changed"]),
        encode_json(summary),
        if(weaken?,
          do: encode_json(existing["current_summary"]),
          else: maybe_encode(existing["prior_summary"])
        ),
        encode_json(history),
        count,
        miss_at,
        miss_through,
        encode_json(run["readiness"]),
        now,
        existing["id"]
      ]
    )

    reload_candidate(existing["id"])
  end

  defp persist_contradiction(entry, existing, run, now) do
    evidence =
      insert_evidence(Map.put(entry, "decision", "contradiction"), existing["id"], run, true, now)

    direction = entry_direction(entry)
    same_pending? = direction != nil and direction == existing["pending_direction"]
    current_through = run["window_to"]
    previous_through = existing["last_contradiction_through"]
    separated? = separated_windows?(previous_through, current_through, 28)

    {count, contradiction_at, contradiction_through} =
      cond do
        not same_pending? ->
          {1, now, current_through}

        separated? ->
          {(existing["contradiction_count"] || 0) + 1, now, current_through}

        true ->
          {
            existing["contradiction_count"] || 1,
            existing["last_contradiction_at"],
            previous_through
          }
      end

    flip? = count >= 2 and is_map(entry["candidate"])

    if flip? do
      candidate = entry["candidate"]
      summary = Map.put(candidate["current_summary"], "evidence_state", "recurring")

      history =
        append_history(existing["history"], %{
          "at" => now,
          "event" => "direction_flipped",
          "run_id" => run["id"],
          "from_direction" => current_direction(existing),
          "to_direction" => direction,
          "from_evidence_state" => existing["evidence_state"],
          "to_evidence_state" => "recurring"
        })

      Repo.query!(
        """
        UPDATE pattern_candidates
        SET fingerprint = ?, semantic_fingerprint = ?, pattern_type = ?, factor_key = ?,
            outcome_key = ?, lag_days = ?, source_key = ?, last_run_id = ?, canonical_run_id = ?,
            canonical_evidence_id = ?, latest_evidence_id = ?,
            window_from = ?, window_to = ?, evidence_state = 'recurring', last_seen = ?,
            last_checked = ?, last_changed = ?, current_evidence = ?, current_summary = ?,
            prior_summary = ?, history = ?, evidence_model_version = ?, readiness = ?,
            comparable_miss_count = 0, last_comparable_miss_at = NULL, pending_direction = NULL,
            last_comparable_miss_through = NULL, contradiction_count = 0,
            last_contradiction_at = NULL, last_contradiction_through = NULL,
            confirmation_count = 1, confirmed_through = ?, updated_at = ?
        WHERE id = ?
        """,
        [
          candidate["fingerprint"],
          entry["semantic_fingerprint"],
          candidate["pattern_type"],
          candidate["factor_key"],
          candidate["outcome_key"],
          candidate["lag_days"],
          candidate["source_key"],
          run["id"],
          run["id"],
          evidence["id"],
          evidence["id"],
          candidate["window_from"],
          candidate["window_to"],
          now,
          now,
          now,
          encode_json(candidate["current_evidence"]),
          encode_json(summary),
          encode_json(existing["current_summary"]),
          encode_json(history),
          run["evidence_model_version"],
          encode_json(run["readiness"]),
          run["window_to"],
          now,
          existing["id"]
        ]
      )
    else
      history =
        append_history(existing["history"], %{
          "at" => now,
          "event" => "pending_contradiction",
          "run_id" => run["id"],
          "pending_direction" => direction,
          "confirmation_count" => count,
          "from_evidence_state" => existing["evidence_state"],
          "to_evidence_state" => existing["evidence_state"]
        })

      Repo.query!(
        """
        UPDATE pattern_candidates
        SET last_run_id = ?, latest_evidence_id = ?, last_checked = ?, history = ?,
            readiness = ?, comparable_miss_count = 0, last_comparable_miss_at = NULL,
            last_comparable_miss_through = NULL, pending_direction = ?, contradiction_count = ?,
            last_contradiction_at = ?, last_contradiction_through = ?, updated_at = ?
        WHERE id = ?
        """,
        [
          run["id"],
          evidence["id"],
          now,
          encode_json(history),
          encode_json(run["readiness"]),
          direction,
          count,
          contradiction_at,
          contradiction_through,
          now,
          existing["id"]
        ]
      )
    end

    {reload_candidate(existing["id"]), evidence}
  end

  defp insert_evidence(entry, candidate_id, run, authoritative?, now) do
    candidate = entry["candidate"] || %{}
    evidence_state = candidate["evidence_state"] || entry["evidence_state"] || "tentative"
    evidence_state = if evidence_state in @evidence_states, do: evidence_state, else: "tentative"

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO pattern_evidence
          (run_id, candidate_id, fingerprint, semantic_fingerprint, pattern_type, factor_key,
           outcome_key, lag_days, source_key, scan_kind, evidence_model_version, evidence_state,
           decision, candidate_authoritative, readiness, evidence, summary, observed_at, inserted_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        RETURNING id
        """,
        [
          run["id"],
          candidate_id,
          entry["fingerprint"],
          entry["semantic_fingerprint"],
          entry["pattern_type"],
          entry["factor_key"],
          entry["outcome_key"],
          entry["lag_days"],
          entry["source_key"],
          run["scan_kind"],
          run["evidence_model_version"],
          evidence_state,
          entry["decision"],
          bool_int(authoritative?),
          encode_json(run["readiness"]),
          encode_json(entry["evidence"]),
          encode_json(entry["summary"]),
          run["scan_completed_at"],
          now
        ]
      )

    Repo.query!("SELECT * FROM pattern_evidence WHERE id = ?", [id])
    |> one_map()
    |> decode_evidence()
  end

  defp point_candidate(id, evidence_id, canonical_run_id, now) do
    Repo.query!(
      """
      UPDATE pattern_candidates
      SET latest_evidence_id = ?,
          canonical_evidence_id = CASE WHEN ? IS NULL THEN canonical_evidence_id ELSE ? END,
          canonical_run_id = COALESCE(?, canonical_run_id), updated_at = ?
      WHERE id = ?
      """,
      [evidence_id, canonical_run_id, evidence_id, canonical_run_id, now, id]
    )
  end

  defp insert_run(attrs, candidate_count, now) do
    status = value(attrs, "status", "completed") |> to_string()
    scan_kind = value(attrs, "scan_kind", "canonical") |> to_string()

    with :ok <- validate_member(status, @statuses, "status"),
         :ok <- validate_member(scan_kind, Enum.take(@scan_kinds, 2), "scan_kind") do
      started = int(value(attrs, "scan_started_at", now), now)
      completed = int(value(attrs, "scan_completed_at", now), now)
      readiness = value(attrs, "readiness", %{}) || %{}
      authoritative? = value(attrs, "authoritative", false) == true

      %{rows: [[id]]} =
        Repo.query!(
          """
          INSERT INTO pattern_runs
            (scan_started_at, scan_completed_at, status, window_from, window_to, algorithm_version,
             candidate_count, metadata, scan_request_id, scan_kind, authoritative,
             evidence_model_version, feature_version, readiness, rejection_funnel,
             feature_coverage, warnings, duration_ms, inserted_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          RETURNING id
          """,
          [
            started,
            completed,
            status,
            nullable_string(value(attrs, "window_from", value(attrs, "from", nil))),
            nullable_string(value(attrs, "window_to", value(attrs, "to", nil))),
            value(attrs, "algorithm_version", "patterns-v2") |> to_string(),
            candidate_count,
            encode_json(value(attrs, "metadata", %{})),
            value(attrs, "scan_request_id", nil),
            scan_kind,
            bool_int(authoritative?),
            int(value(attrs, "evidence_model_version", 2), 2),
            value(attrs, "feature_version", nil),
            encode_json(readiness),
            encode_json(value(attrs, "rejection_funnel", %{})),
            encode_json(value(attrs, "feature_coverage", %{})),
            encode_json(value(attrs, "warnings", [])),
            value(attrs, "duration_ms", nil),
            now,
            now
          ]
        )

      {:ok, get_run(id)}
    end
  end

  defp insert_sources(run_id, attrs, now) do
    attrs
    |> value("source_aggregates", [])
    |> List.wrap()
    |> Enum.take(100)
    |> Enum.each(fn source ->
      Repo.query!(
        """
        INSERT INTO pattern_run_sources
          (run_id, source_name, state, reason_code, observed_days, expected_days, coverage,
           first_observed_on, last_observed_on, details, inserted_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(run_id, source_name) DO NOTHING
        """,
        [
          run_id,
          value(source, "source_name", value(source, "source", "unknown")) |> to_string(),
          normalized_source_state(value(source, "state", "unknown")),
          nullable_string(value(source, "reason_code", value(source, "reason", nil))),
          int(value(source, "observed_days", 0), 0),
          int(value(source, "expected_days", 0), 0),
          number_or_nil(value(source, "coverage", nil)),
          nullable_string(value(source, "first_observed_on", nil)),
          nullable_string(value(source, "last_observed_on", nil)),
          encode_json(value(source, "details", %{})),
          now
        ]
      )
    end)
  end

  defp evidence_entries(candidates, evaluations) do
    with {:ok, normalized_candidates} <- normalize_candidates(candidates),
         {:ok, normalized_evaluations} <- normalize_evaluations(evaluations) do
      by_semantic = Map.new(normalized_candidates, &{&1["semantic_fingerprint"], &1})

      evaluated =
        Enum.map(normalized_evaluations, fn evaluation ->
          candidate = Map.get(by_semantic, evaluation["semantic_fingerprint"])
          entry(evaluation, candidate)
        end)

      evaluated_keys = MapSet.new(evaluated, & &1["semantic_fingerprint"])

      implicit_hits =
        normalized_candidates
        |> Enum.reject(&MapSet.member?(evaluated_keys, &1["semantic_fingerprint"]))
        |> Enum.map(&entry(%{"decision" => "hit"}, &1))

      {:ok, evaluated ++ implicit_hits}
    end
  end

  defp entry(evaluation, candidate) do
    semantic = evaluation["semantic_fingerprint"] || candidate["semantic_fingerprint"]

    %{
      "candidate" => candidate,
      "decision" => evaluation["decision"] || "hit",
      "fingerprint" => (candidate && candidate["fingerprint"]) || semantic,
      "semantic_fingerprint" => semantic,
      "pattern_type" => (candidate && candidate["pattern_type"]) || "declared_hypothesis",
      "factor_key" => evaluation["factor"] || (candidate && candidate["factor_key"]) || "unknown",
      "outcome_key" =>
        evaluation["outcome"] || (candidate && candidate["outcome_key"]) || "unknown",
      "lag_days" => int(evaluation["lag_days"] || (candidate && candidate["lag_days"]), 0),
      "source_key" => source_key(evaluation, candidate),
      "evidence_state" => candidate && candidate["evidence_state"],
      "evidence" =>
        if(candidate,
          do: Map.put(candidate["current_evidence"], "evaluation", evaluation),
          else: evaluation
        ),
      "summary" => (candidate && candidate["current_summary"]) || evaluation
    }
  end

  defp normalize_candidates(candidates) do
    reduce_maps(candidates, fn candidate ->
      pattern_type = value(candidate, "pattern_type", nil)
      factor_key = value(candidate, "factor_key", value(candidate, "factor", nil))
      outcome_key = value(candidate, "outcome_key", value(candidate, "outcome", nil))
      evidence_state = value(candidate, "evidence_state", "tentative") |> to_string()

      with :ok <- required(pattern_type, "pattern_type"),
           :ok <- required(factor_key, "factor_key"),
           :ok <- required(outcome_key, "outcome_key"),
           :ok <- validate_member(evidence_state, @evidence_states, "evidence_state") do
        lag_days = int(value(candidate, "lag_days", 0), 0)
        source_key = value(candidate, "source_key", nil) || source_key(candidate, nil)

        identity = %{
          "pattern_type" => to_string(pattern_type),
          "factor_key" => to_string(factor_key),
          "outcome_key" => to_string(outcome_key),
          "lag_days" => lag_days
        }

        semantic =
          value(candidate, "semantic_fingerprint", nil) ||
            fingerprint(Map.drop(identity, ["pattern_type"]))

        evidence = value(candidate, "evidence", Map.drop(candidate, ["summary"])) || %{}
        summary = value(candidate, "summary", %{}) |> normalize_summary(evidence_state)

        {:ok,
         %{
           "fingerprint" =>
             value(candidate, "fingerprint", nil) ||
               fingerprint(Map.put(identity, "source_key", source_key)),
           "semantic_fingerprint" => to_string(semantic),
           "pattern_type" => to_string(pattern_type),
           "factor_key" => to_string(factor_key),
           "outcome_key" => to_string(outcome_key),
           "lag_days" => lag_days,
           "source_key" => nullable_string(source_key),
           "window_from" =>
             nullable_string(value(candidate, "window_from", value(candidate, "from", nil))),
           "window_to" =>
             nullable_string(value(candidate, "window_to", value(candidate, "to", nil))),
           "evidence_state" => evidence_state,
           "current_evidence" => evidence,
           "current_summary" => summary
         }}
      end
    end)
  end

  defp normalize_evaluations(evaluations) do
    reduce_maps(evaluations, fn evaluation ->
      decision = value(evaluation, "decision", "not_evaluable") |> to_string()
      semantic = value(evaluation, "semantic_fingerprint", nil)

      with :ok <- required(semantic, "semantic_fingerprint"),
           :ok <- validate_member(decision, @decisions, "decision") do
        {:ok,
         evaluation
         |> stringify_keys()
         |> Map.put("semantic_fingerprint", to_string(semantic))
         |> Map.put("decision", decision)}
      end
    end)
  end

  defp reduce_maps(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn
      %{} = item, {:ok, acc} ->
        case fun.(item) do
          {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
          {:error, message} -> {:halt, {:error, message}}
        end

      _item, _acc ->
        {:halt, {:error, "candidate and evaluation entries must be maps"}}
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp find_candidate(entry) do
    semantic = entry["semantic_fingerprint"]

    direct =
      Repo.query!(
        """
        SELECT * FROM pattern_candidates
        WHERE semantic_fingerprint = ? OR fingerprint = ?
        ORDER BY CASE WHEN semantic_fingerprint = ? THEN 0 ELSE 1 END, id ASC LIMIT 1
        """,
        [semantic, entry["fingerprint"], semantic]
      )
      |> one_map()
      |> decode_candidate()

    direct || legacy_candidate(entry)
  end

  # v1 had no semantic fingerprint. Adopt only an unambiguous legacy identity,
  # preserving its id and owner preference; two possible rows fail closed.
  defp legacy_candidate(entry) do
    rows =
      Repo.query!(
        """
        SELECT * FROM pattern_candidates
        WHERE evidence_model_version = 1 AND factor_key = ? AND outcome_key = ? AND lag_days = ?
        ORDER BY id ASC LIMIT 2
        """,
        [entry["factor_key"], entry["outcome_key"], entry["lag_days"]]
      )
      |> rows_to_maps()

    case rows do
      [row] -> decode_candidate(row)
      _ -> nil
    end
  end

  defp reload_candidate(id) do
    Repo.query!("SELECT * FROM pattern_candidates WHERE id = ?", [id])
    |> one_map()
    |> decode_candidate()
  end

  defp direction_changed?(nil, _entry), do: false

  defp direction_changed?(existing, entry) do
    existing_direction = current_direction(existing)
    new_direction = entry_direction(entry)

    is_binary(existing_direction) and is_binary(new_direction) and
      existing_direction != new_direction
  end

  defp current_direction(candidate) do
    get_in(candidate, ["current_evidence", "direction"]) ||
      get_in(candidate, ["current_summary", "direction"])
  end

  defp entry_direction(entry) do
    get_in(entry, ["candidate", "current_evidence", "direction"]) ||
      get_in(entry, ["candidate", "current_summary", "direction"]) ||
      get_in(entry, ["evidence", "direction"])
  end

  defp confirmation_transition(existing, candidate, run) do
    desired = candidate["evidence_state"]

    cond do
      run["evidence_model_version"] < 2 ->
        {desired, existing["confirmation_count"] || 0, existing["confirmed_through"]}

      existing["evidence_model_version"] < 2 ->
        initial_confirmation(desired, run["window_to"])

      existing["evidence_state"] == "weakened" ->
        initial_confirmation(desired, run["window_to"])

      desired == "recurring" and is_nil(existing["confirmed_through"]) ->
        {"recurring", 1, run["window_to"]}

      desired == "recurring" and
          separated_windows?(existing["confirmed_through"], run["window_to"], 91) ->
        count = (existing["confirmation_count"] || 1) + 1
        {if(count >= 2, do: "robust", else: "recurring"), count, run["window_to"]}

      desired == "recurring" ->
        state = if existing["evidence_state"] == "robust", do: "robust", else: "recurring"
        {state, max(existing["confirmation_count"] || 1, 1), existing["confirmed_through"]}

      true ->
        # A training-only same-direction observation is not evidence against an
        # already held-out confirmation. It clears misses but does not promote.
        {existing["evidence_state"], existing["confirmation_count"] || 0,
         existing["confirmed_through"]}
    end
  end

  defp initial_confirmation("recurring", through), do: {"recurring", 1, through}
  defp initial_confirmation(_state, _through), do: {"tentative", 0, nil}

  defp separated_windows?(nil, _current, _days), do: false
  defp separated_windows?(_previous, nil, _days), do: false

  defp separated_windows?(previous, current, days) do
    with {:ok, previous_date} <- Date.from_iso8601(previous),
         {:ok, current_date} <- Date.from_iso8601(current) do
      Date.diff(current_date, previous_date) >= days
    else
      _ -> false
    end
  end

  defp attach_sources(nil), do: nil

  defp attach_sources(run) do
    sources =
      Repo.query!(
        "SELECT * FROM pattern_run_sources WHERE run_id = ? ORDER BY source_name ASC LIMIT 100",
        [run["id"]]
      )
      |> rows_to_maps()
      |> Enum.map(&decode_source/1)

    Map.put(run, "source_aggregates", sources)
  end

  defp attach_sources_many([]), do: []

  defp attach_sources_many(runs) do
    ids = Enum.map(runs, & &1["id"])
    placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

    by_run =
      Repo.query!(
        """
        SELECT * FROM pattern_run_sources
        WHERE run_id IN (#{placeholders})
        ORDER BY run_id ASC, source_name ASC
        """,
        ids
      )
      |> rows_to_maps()
      |> Enum.map(&decode_source/1)
      |> Enum.group_by(& &1["run_id"])

    Enum.map(runs, &Map.put(&1, "source_aggregates", Map.get(by_run, &1["id"], [])))
  end

  defp decode_run(nil), do: nil

  defp decode_run(row) do
    row
    |> decode_json_fields(~w(metadata readiness rejection_funnel feature_coverage warnings))
    |> Map.update("authoritative", false, &(&1 in [true, 1]))
  end

  defp decode_candidate(nil), do: nil

  defp decode_candidate(row) do
    row
    |> decode_json_fields(~w(current_evidence current_summary prior_summary history readiness))
  end

  defp decode_evidence(nil), do: nil

  defp decode_evidence(row) do
    row
    |> decode_json_fields(~w(readiness evidence summary))
    |> Map.update("candidate_authoritative", false, &(&1 in [true, 1]))
  end

  defp decode_source(row), do: decode_json_fields(row, ~w(details))

  defp decode_json_fields(row, fields) do
    Enum.reduce(fields, row, fn field, acc ->
      Map.update(acc, field, nil, fn
        nil -> nil
        value when is_binary(value) -> Jason.decode!(value)
        value -> value
      end)
    end)
  end

  defp normalized_source_state(state) do
    state = to_string(state)
    if state in ~w(ready no_history skipped truncated failed unknown), do: state, else: "unknown"
  end

  defp source_key(evaluation, candidate) do
    direct = candidate && candidate["source_key"]

    direct ||
      value(evaluation, "outcome_sources", [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.sort()
      |> Enum.join(",")
      |> nullable_string()
  end

  defp normalize_summary(%{} = summary, state), do: Map.put(summary, "evidence_state", state)

  defp normalize_summary(summary, state) when is_binary(summary),
    do: %{"text" => summary, "evidence_state" => state}

  defp normalize_summary(_summary, state), do: %{"evidence_state" => state}

  defp append_history(history, event), do: (List.wrap(history) ++ [event]) |> Enum.take(-25)

  defp validate_member(value, allowed, field) do
    if value in allowed,
      do: :ok,
      else: {:error, "unknown #{field}: #{value} (one of #{Enum.join(allowed, ", ")})"}
  end

  defp required(value, field) when value in [nil, ""], do: {:error, "#{field} is required"}
  defp required(_value, _field), do: :ok

  defp value(map, key, default) when is_map(map) do
    Map.get(map, key, Map.get(map, existing_atom(key), default))
  end

  defp value(_map, _key, default), do: default

  defp existing_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :__missing_key__
  end

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp rows_to_maps(%{rows: rows, columns: columns}) do
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end

  defp one_map(%{rows: [], columns: _columns}), do: nil
  defp one_map(%{rows: [row | _], columns: columns}), do: columns |> Enum.zip(row) |> Map.new()

  defp fingerprint(identity),
    do: :crypto.hash(:sha256, encode_json(identity)) |> Base.encode16(case: :lower)

  defp encode_json(value), do: Jason.encode!(sort_json(value || %{}))
  defp maybe_encode(nil), do: nil
  defp maybe_encode(value), do: encode_json(value)

  defp sort_json(%{} = map) do
    map
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Map.new(fn {key, value} -> {to_string(key), sort_json(value)} end)
  end

  defp sort_json(list) when is_list(list), do: Enum.map(list, &sort_json/1)
  defp sort_json(value), do: value

  defp nullable_string(nil), do: nil
  defp nullable_string(""), do: nil
  defp nullable_string(value), do: to_string(value)

  defp number_or_nil(value) when is_number(value), do: value
  defp number_or_nil(_value), do: nil

  defp int(value, _default) when is_integer(value), do: value
  defp int(value, _default) when is_float(value), do: trunc(value)

  defp int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _ -> default
    end
  end

  defp int(_value, default), do: default
  defp bool_int(true), do: 1
  defp bool_int(_value), do: 0

  defp clamp_limit(value, max, _default) when is_integer(value) and value > 0, do: min(value, max)
  defp clamp_limit(_value, _max, default), do: default

  defp nonnegative_offset!(offset) when is_integer(offset) and offset >= 0, do: offset

  defp nonnegative_offset!(_offset),
    do: raise(ArgumentError, "offset must be a nonnegative integer")

  defp now_ms, do: System.system_time(:millisecond)
end
