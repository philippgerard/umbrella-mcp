defmodule Mcp.Health.Symptoms do
  @moduledoc false

  alias Mcp.Observation
  alias Mcp.Observation.EnrichmentWorker
  alias Mcp.Observation.Normalize
  alias Mcp.Observation.Terms
  alias Mcp.Repos.Health, as: Repo

  @reported_bases ~w(explicit_statement prompted_rating manual)
  @observed_bases ~w(conversation_inference imported_observation other)
  @states ~w(present resolved)
  @public_fields ~w(
    id
    source
    recorded_by
    observed_at
    local_date
    evidence_kind
    basis
    review_status
    reviewed_by
    reviewed_at
    symptom
    symptom_key
    canonical_symptom
    canonical_key
    state
    severity
    body_area
    notes
    confidence
    normalization_status
    normalization_method
    normalization_confidence
    normalization_suggestion
    normalization_model
    normalization_version
    normalization_reason
    normalization_catalog_revision
    normalization_attempted_at
    normalization_retry_after
    created_at
    updated_at
  )

  def report(params, caller), do: record("reported", params, caller)
  def observe(params, caller), do: record("observed", params, caller)

  def taxonomy do
    inputs = term_inputs()
    Normalize.taxonomy("symptom", inputs.catalog)
  end

  def list(params \\ %{}) do
    symptom_key =
      case params["symptom"] do
        value when is_binary(value) -> Observation.normalize_key(value)
        _ -> nil
      end

    {where, values} =
      filters([
        clause("local_date >= ?", params["from"]),
        clause("local_date <= ?", params["to"]),
        symptom_clause(symptom_key),
        clause("evidence_kind = ?", params["evidence_kind"]),
        clause("review_status = ?", params["review_status"]),
        normalization_clause(params["normalization_status"]),
        clause("state = ?", params["state"])
      ])

    Observation.query_maps(
      Repo,
      "SELECT * FROM symptom_observations WHERE #{where} ORDER BY observed_at DESC, id DESC LIMIT ?",
      values ++ [Observation.limit(params["limit"])]
    )
    |> Enum.map(&public_row/1)
  end

  def review(id, status, caller, params \\ %{})

  def review(id, status, caller, params) when is_integer(id) do
    Repo.transact(fn -> review_locked(id, status, caller, params) end, mode: :immediate)
    |> notify_pending()
  end

  def review(_id, _status, _caller, _params), do: {:error, "id must be an integer"}

  defp review_locked(id, status, caller, params) do
    with {:ok, status} <- Observation.enum(status, ~w(confirmed rejected), nil, "status"),
         [row] <-
           Observation.query_maps(Repo, "SELECT * FROM symptom_observations WHERE id = ?", [id]),
         {:ok, normalization} <- reviewed_normalization(row, params["canonical_symptom"]) do
      changed = row["review_status"] != status or normalization.changed?

      if changed do
        reviewed_at = Observation.now_iso()

        Repo.query!(
          """
          UPDATE symptom_observations
          SET review_status = ?, reviewed_by = ?, reviewed_at = ?,
              canonical_symptom = ?, canonical_key = ?, normalization_status = ?,
              normalization_method = ?, normalization_confidence = ?,
              normalization_suggestion = ?, normalization_model = ?, normalization_version = ?,
              normalization_reason = ?, normalization_catalog_revision = ?,
              normalization_attempted_at = ?, normalization_retry_after = ?,
              updated_at = CAST(unixepoch('subsec')*1000 AS INTEGER)
          WHERE id = ?
          """,
          [
            status,
            caller["recorded_by"],
            reviewed_at,
            normalization.canonical,
            normalization.canonical_key,
            normalization.status,
            normalization.method,
            normalization.confidence,
            normalization.suggestion,
            normalization.model,
            normalization.version,
            normalization.reason,
            normalization.catalog_revision,
            normalization.attempted_at,
            normalization.retry_after,
            id
          ]
        )

        if normalization.term_entry do
          Terms.upsert("symptom", Repo, normalization.term_entry, caller["recorded_by"])
        end

        updated =
          Observation.query_maps(Repo, "SELECT * FROM symptom_observations WHERE id = ?", [id])
          |> List.first()

        {:ok, %{"operation" => "updated", "symptom" => public_row(updated)}}
      else
        if normalization.term_entry do
          Terms.upsert("symptom", Repo, normalization.term_entry, caller["recorded_by"])
        end

        {:ok, %{"operation" => "unchanged", "symptom" => public_row(row)}}
      end
    else
      [] -> {:error, "symptom observation #{id} not found"}
      {:error, _} = error -> error
    end
  end

  def summary(date \\ nil) do
    target = date || Mcp.Health.today_local()

    symptoms =
      Observation.query_maps(
        Repo,
        """
        SELECT
          canonical_key,
          MIN(canonical_symptom) AS symptom,
          COUNT(*) AS observation_count,
          SUM(CASE WHEN state = 'present' THEN 1 ELSE 0 END) AS present_count,
          SUM(CASE WHEN state = 'resolved' THEN 1 ELSE 0 END) AS resolved_count,
          ROUND(AVG(severity), 2) AS severity_avg,
          MAX(severity) AS severity_max
        FROM symptom_observations
        WHERE local_date = ? AND review_status = 'confirmed' AND normalization_status = 'accepted'
        GROUP BY canonical_key
        ORDER BY canonical_key
        """,
        [target]
      )
      |> Enum.map(&drop_nulls/1)

    unmapped =
      Observation.query_maps(
        Repo,
        """
        SELECT
          symptom_key,
          MIN(symptom) AS symptom,
          COUNT(*) AS observation_count,
          MAX(normalization_status) AS normalization_status,
          MAX(normalization_suggestion) AS normalization_suggestion
        FROM symptom_observations
        WHERE local_date = ? AND review_status = 'confirmed' AND normalization_status <> 'accepted'
        GROUP BY symptom_key
        ORDER BY symptom_key
        """,
        [target]
      )
      |> Enum.map(&drop_nulls/1)

    counts =
      Observation.query_maps(
        Repo,
        """
        SELECT review_status, COUNT(*) AS count
        FROM symptom_observations
        WHERE local_date = ?
        GROUP BY review_status
        """,
        [target]
      )
      |> Map.new(&{&1["review_status"], &1["count"]})

    normalization_review_count =
      case Repo.query!(
             "SELECT COUNT(*) FROM symptom_observations WHERE local_date = ? AND review_status <> 'rejected' AND normalization_status <> 'accepted'",
             [target]
           ) do
        %{rows: [[count]]} -> count
      end

    %{
      "date" => target,
      "symptoms" => symptoms,
      "unmapped_symptoms" => unmapped,
      "normalization_review_count" => normalization_review_count,
      "confirmed_observation_count" => Map.get(counts, "confirmed", 0),
      "unconfirmed_count" => Map.get(counts, "unconfirmed", 0),
      "rejected_count" => Map.get(counts, "rejected", 0)
    }
  end

  @doc """
  Confirmed + accepted daily symptom aggregates over an inclusive local-date range.

  Days without accepted symptom observations are absent. Missing days are not zeroes.
  """
  def daily_features(from, to) when is_binary(from) and is_binary(to) and from <= to do
    Observation.query_maps(
      Repo,
      """
      SELECT
        local_date AS date,
        COUNT(*) AS accepted_observation_count,
        SUM(CASE WHEN state = 'present' THEN 1 ELSE 0 END) AS accepted_present_count,
        SUM(CASE WHEN state = 'resolved' THEN 1 ELSE 0 END) AS accepted_resolved_count,
        COUNT(DISTINCT canonical_key) AS accepted_symptom_count,
        ROUND(AVG(severity), 2) AS severity_avg,
        MAX(severity) AS severity_max
      FROM symptom_observations
      WHERE local_date >= ? AND local_date <= ?
        AND review_status = 'confirmed'
        AND normalization_status = 'accepted'
      GROUP BY local_date
      ORDER BY local_date ASC
      """,
      [from, to]
    )
    |> Enum.map(&drop_nulls/1)
  end

  def daily_features(_from, _to), do: []

  defp record(kind, params, caller) do
    Repo.transact(fn -> insert(kind, params, caller) end, mode: :immediate)
    |> notify_pending()
  end

  defp notify_pending({:ok, %{"operation" => operation, "symptom" => row}} = result)
       when operation in ["inserted", "updated"] do
    if row["normalization_status"] == "pending" do
      EnrichmentWorker.notify("symptom", row["id"])
    end

    result
  end

  defp notify_pending(result), do: result

  defp insert(kind, params, caller) do
    with {:ok, symptom} <- short_symptom(params["symptom"]),
         {:ok, symptom_key} <- symptom_key(symptom),
         {:ok, observed_at} <- Observation.timestamp(params["observed_at"]),
         {:ok, request_id} <- Observation.request_id(params["client_request_id"]),
         {:ok, state} <- Observation.enum(params["state"], @states, "present", "state"),
         {:ok, severity} <- Observation.number(params["severity"], 0, 10, "severity"),
         {:ok, basis} <- basis(kind, params["basis"]),
         {:ok, confidence} <- confidence(kind, params["confidence"]) do
      source = caller["source"]

      case find_by_request(source, request_id) do
        [row] ->
          result("existing", request_id, row)

        [] ->
          with {:ok, normalization} <-
                 normalize(symptom, params["canonical_symptom"], caller) do
            local_date = Mcp.Health.local_date(observed_at)
            review_status = if kind == "reported", do: "confirmed", else: "unconfirmed"

            %{rows: inserted_rows} =
              Repo.query!(
                """
                INSERT INTO symptom_observations
                  (source, source_event_id, recorded_by, connection_id, observed_at, local_date,
                   evidence_kind, basis, review_status, symptom, symptom_key, state, severity,
                   body_area, notes, confidence, canonical_symptom, canonical_key,
                   normalization_status, normalization_method, normalization_confidence,
                   normalization_suggestion, normalization_model, normalization_version,
                   normalization_reason, normalization_catalog_revision,
                   normalization_attempted_at, normalization_retry_after)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(source, source_event_id) DO NOTHING
                RETURNING id
                """,
                [
                  source,
                  request_id,
                  caller["recorded_by"],
                  caller["connection_id"],
                  observed_at,
                  local_date,
                  kind,
                  basis,
                  review_status,
                  symptom,
                  symptom_key,
                  state,
                  severity,
                  Observation.optional_text(params["body_area"]),
                  Observation.optional_text(params["notes"]),
                  confidence,
                  normalization["canonical"],
                  normalization["canonical"] &&
                    Observation.normalize_key(normalization["canonical"]),
                  normalization["status"],
                  normalization["method"],
                  normalization["confidence"],
                  normalization["suggestion"],
                  normalization["model"],
                  normalization["version"],
                  normalization["reason"],
                  normalization["catalog_revision"],
                  normalization["attempted_at"],
                  normalization["retry_after"]
                ]
              )

            if inserted_rows != [] do
              Terms.upsert("symptom", Repo, normalization, caller["recorded_by"])
            end

            [row] = find_by_request(source, request_id)
            result(if(inserted_rows == [], do: "existing", else: "inserted"), request_id, row)
          end
      end
    end
  rescue
    error in DBConnection.ConnectionError -> {:error, Exception.message(error)}
  end

  @doc false
  def pending_terminology_ids do
    %{rows: ids} =
      Repo.query!("""
      SELECT id FROM symptom_observations WHERE normalization_status = 'pending'
        AND review_status <> 'rejected' ORDER BY id LIMIT 100
      """)

    List.flatten(ids)
  end

  @doc false
  def pending_terminology(id) do
    case Repo.query!(
           """
           SELECT symptom, connection_id, recorded_by FROM symptom_observations
           WHERE id = ? AND normalization_status = 'pending' AND review_status <> 'rejected'
           """,
           [id]
         ).rows do
      [[raw, connection_id, recorded_by]] ->
        %{labels: [raw], connection_id: connection_id, recorded_by: recorded_by}

      [] ->
        nil
    end
  end

  @doc false
  def apply_terminology(id, _current, updates) do
    [entry] = Map.values(updates)
    canonical = entry["canonical"]

    Repo.query!(
      """
      UPDATE symptom_observations SET canonical_symptom = ?, canonical_key = ?,
        normalization_status = ?, normalization_method = ?, normalization_confidence = ?,
        normalization_suggestion = ?, normalization_model = ?, normalization_version = ?,
        normalization_reason = ?, normalization_catalog_revision = ?, normalization_attempted_at = ?,
        normalization_retry_after = ?, updated_at = CAST(unixepoch('subsec')*1000 AS INTEGER)
      WHERE id = ?
      """,
      [
        canonical,
        canonical && Observation.normalize_key(canonical),
        entry["status"],
        entry["method"],
        entry["confidence"],
        entry["suggestion"],
        entry["model"],
        entry["version"],
        entry["reason"],
        entry["catalog_revision"],
        entry["attempted_at"],
        entry["retry_after"],
        id
      ]
    )
  end

  defp normalize(symptom, canonical_hint, caller) do
    inputs = term_inputs()

    hints =
      if is_nil(canonical_hint),
        do: %{},
        else: %{symptom => canonical_hint}

    case Normalize.normalize("symptom", [symptom], inputs.catalog, inputs.aliases,
           defer_llm: true,
           cache: inputs.cache,
           canonical_hints: hints,
           connection_id: caller["connection_id"]
         ) do
      {:ok, [normalization]} -> {:ok, normalization}
      {:error, _} = error -> error
    end
  end

  defp reviewed_normalization(row, nil) do
    {:ok,
     %{
       canonical: row["canonical_symptom"],
       canonical_key: row["canonical_key"],
       status: row["normalization_status"],
       method: row["normalization_method"],
       confidence: row["normalization_confidence"],
       suggestion: row["normalization_suggestion"],
       model: row["normalization_model"],
       version: row["normalization_version"] || Normalize.version(),
       reason: row["normalization_reason"],
       catalog_revision: row["normalization_catalog_revision"],
       attempted_at: row["normalization_attempted_at"],
       retry_after: row["normalization_retry_after"],
       term_entry: nil,
       changed?: false
     }}
  end

  defp reviewed_normalization(row, canonical) do
    with {:ok, canonical} <- Observation.required_text(canonical, "canonical_symptom"),
         :ok <- max_bytes(canonical, 100, "canonical_symptom"),
         {:ok, _key} <- symptom_key(canonical) do
      inputs = term_inputs()
      canonical = Normalize.canonical(canonical)
      catalog = Normalize.catalog_values("symptom", [canonical | inputs.catalog])
      revision = Normalize.catalog_revision(catalog)
      entry = Normalize.owner(row["symptom"], canonical, revision)

      fields = %{
        canonical: entry["canonical"],
        canonical_key: Observation.normalize_key(entry["canonical"]),
        status: entry["status"],
        method: entry["method"],
        confidence: entry["confidence"],
        suggestion: entry["suggestion"],
        model: entry["model"],
        version: entry["version"],
        reason: entry["reason"],
        catalog_revision: entry["catalog_revision"],
        attempted_at: entry["attempted_at"],
        retry_after: entry["retry_after"],
        term_entry: entry
      }

      {:ok, Map.put(fields, :changed?, normalization_changed?(row, fields))}
    end
  end

  defp normalization_changed?(row, fields) do
    row["canonical_symptom"] != fields.canonical or row["canonical_key"] != fields.canonical_key or
      row["normalization_status"] != fields.status or
      row["normalization_method"] != fields.method or
      row["normalization_catalog_revision"] != fields.catalog_revision
  end

  defp term_inputs do
    "symptom"
    |> Terms.list(Repo)
    |> Terms.inputs()
  end

  defp symptom_key(symptom) do
    case Observation.normalize_key(symptom) do
      "" -> {:error, "symptom must contain at least one letter or number"}
      key -> {:ok, key}
    end
  end

  defp short_symptom(value) do
    with {:ok, symptom} <- Observation.required_text(value, "symptom"),
         :ok <- max_bytes(symptom, 100, "symptom") do
      {:ok, symptom}
    end
  end

  defp max_bytes(value, max, field) do
    if byte_size(value) <= max,
      do: :ok,
      else: {:error, "#{field} must be at most #{max} bytes"}
  end

  defp find_by_request(source, request_id) do
    Observation.query_maps(
      Repo,
      "SELECT * FROM symptom_observations WHERE source = ? AND source_event_id = ?",
      [source, request_id]
    )
  end

  defp result(operation, request_id, row) do
    {:ok,
     %{
       "operation" => operation,
       "client_request_id" => request_id,
       "symptom" => public_row(row)
     }}
  end

  defp basis("reported", value),
    do: Observation.enum(value, @reported_bases, "explicit_statement", "basis")

  defp basis("observed", value),
    do: Observation.enum(value, @observed_bases, "conversation_inference", "basis")

  defp confidence("reported", _value), do: {:ok, nil}

  defp confidence("observed", value),
    do: Observation.number(value, 0, 1, "confidence", required: true)

  defp public_row(row) do
    row
    |> Map.take(@public_fields)
    |> Map.put(
      "normalization_status",
      Normalize.visible_status(row["normalization_status"], row["review_status"])
    )
    |> Map.put("client_request_id", row["source_event_id"])
    |> drop_nulls()
  end

  defp drop_nulls(map), do: :maps.filter(fn _key, value -> value != nil end, map)

  defp clause(_sql, nil), do: nil
  defp clause(sql, value), do: {sql, [value]}

  defp normalization_clause("paused"),
    do: {"normalization_status = 'pending' AND review_status = 'rejected'", []}

  defp normalization_clause("pending"),
    do: {"normalization_status = 'pending' AND review_status <> 'rejected'", []}

  defp normalization_clause(status), do: clause("normalization_status = ?", status)

  defp symptom_clause(nil), do: nil
  defp symptom_clause(key), do: {"(symptom_key = ? OR canonical_key = ?)", [key, key]}

  defp filters(clauses) do
    clauses = Enum.reject(clauses, &is_nil/1)

    case clauses do
      [] -> {"1", []}
      _ -> {Enum.map_join(clauses, " AND ", &elem(&1, 0)), Enum.flat_map(clauses, &elem(&1, 1))}
    end
  end
end
