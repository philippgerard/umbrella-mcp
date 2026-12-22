defmodule Mcp.Mood do
  @moduledoc """
  Structured mood observations with explicit evidence, review, and label normalization.

  Direct reports are confirmed immediately. Agent inferences require a confidence
  score and start unconfirmed. Raw labels are retained while accepted canonical
  labels drive aggregates. Catalog-validated caller hints and cached terminology
  resolve before advisory LLM normalization, which never blocks a write.
  """

  alias Mcp.Observation
  alias Mcp.Observation.EnrichmentWorker
  alias Mcp.Observation.Normalize
  alias Mcp.Observation.Terms
  alias Mcp.Repos.Mood, as: Repo

  @reported_bases ~w(explicit_statement prompted_rating manual)
  @observed_bases ~w(conversation_inference imported_observation other)

  def report(params, caller), do: record("reported", params, caller)
  def observe(params, caller), do: record("observed", params, caller)

  def taxonomy do
    inputs = term_inputs()
    Normalize.taxonomy("mood", inputs.catalog)
  end

  def list(params \\ %{}) do
    {where, values} =
      filters([
        clause("local_date >= ?", params["from"]),
        clause("local_date <= ?", params["to"]),
        clause("evidence_kind = ?", params["evidence_kind"]),
        clause("review_status = ?", params["review_status"]),
        normalization_clause(params["needs_normalization"])
      ])

    Observation.query_maps(
      Repo,
      "SELECT * FROM mood_observations WHERE #{where} ORDER BY observed_at DESC, id DESC LIMIT ?",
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
           Observation.query_maps(Repo, "SELECT * FROM mood_observations WHERE id = ?", [id]),
         {:ok, normalization} <- reviewed_normalizations(row, params["canonical_labels"]) do
      changed = row["review_status"] != status or normalization.changed?

      if changed do
        reviewed_at = Observation.now_iso()

        Repo.query!(
          """
          UPDATE mood_observations
          SET review_status = ?, reviewed_by = ?, reviewed_at = ?,
              canonical_labels_json = ?, label_normalizations_json = ?,
              normalization_review_count = ?,
              updated_at = CAST(unixepoch('subsec')*1000 AS INTEGER)
          WHERE id = ?
          """,
          [
            status,
            caller["recorded_by"],
            reviewed_at,
            normalization.canonical_json,
            normalization.entries_json,
            normalization.review_count,
            id
          ]
        )

        Terms.upsert_all("mood", Repo, normalization.term_entries, caller["recorded_by"])

        updated =
          Observation.query_maps(Repo, "SELECT * FROM mood_observations WHERE id = ?", [id])
          |> List.first()

        {:ok, %{"operation" => "updated", "mood" => public_row(updated)}}
      else
        Terms.upsert_all("mood", Repo, normalization.term_entries, caller["recorded_by"])
        {:ok, %{"operation" => "unchanged", "mood" => public_row(row)}}
      end
    else
      [] -> {:error, "mood observation #{id} not found"}
      {:error, _} = error -> error
    end
  end

  def daily_summary(date \\ nil) do
    target = date || Mcp.Health.today_local()

    rows =
      Observation.query_maps(
        Repo,
        "SELECT * FROM mood_observations WHERE local_date = ? AND review_status = 'confirmed' ORDER BY observed_at",
        [target]
      )
      |> Enum.map(&public_row/1)

    counts =
      Observation.query_maps(
        Repo,
        """
        SELECT review_status, COUNT(*) AS count
        FROM mood_observations
        WHERE local_date = ?
        GROUP BY review_status
        """,
        [target]
      )
      |> Map.new(&{&1["review_status"], &1["count"]})

    normalization_review_count =
      case Repo.query!(
             "SELECT COALESCE(SUM(normalization_review_count), 0) FROM mood_observations WHERE local_date = ? AND review_status <> 'rejected'",
             [target]
           ) do
        %{rows: [[count]]} -> count
      end

    %{
      "date" => target,
      "confirmed_entry_count" => length(rows),
      "unconfirmed_count" => Map.get(counts, "unconfirmed", 0),
      "rejected_count" => Map.get(counts, "rejected", 0),
      "normalization_review_count" => normalization_review_count,
      "valence" => metric(rows, "valence"),
      "arousal" => metric(rows, "arousal"),
      "stress" => metric(rows, "stress"),
      "energy" => metric(rows, "energy"),
      "labels" => label_counts(rows)
    }
  end

  @doc """
  Confirmed daily mood aggregates over an inclusive local-date range, oldest first.

  Days without confirmed mood entries are absent. Missing days are not zeroes.
  """
  def daily_features(from, to) when is_binary(from) and is_binary(to) and from <= to do
    rows =
      Observation.query_maps(
        Repo,
        """
        SELECT * FROM mood_observations
        WHERE local_date >= ? AND local_date <= ? AND review_status = 'confirmed'
        ORDER BY local_date ASC, observed_at ASC
        """,
        [from, to]
      )
      |> Enum.map(&public_row/1)

    rows
    |> Enum.group_by(& &1["local_date"])
    |> Enum.map(fn {date, day_rows} ->
      %{
        "date" => date,
        "confirmed_entry_count" => length(day_rows),
        "valence" => metric(day_rows, "valence"),
        "arousal" => metric(day_rows, "arousal"),
        "stress" => metric(day_rows, "stress"),
        "energy" => metric(day_rows, "energy"),
        "labels" => label_counts(day_rows)
      }
    end)
    |> Enum.sort_by(& &1["date"])
  end

  def daily_features(_from, _to), do: []

  def health_check do
    %{rows: [[count]]} = Repo.query!("SELECT COUNT(*) FROM mood_observations", [])
    %{"status" => "ok", "observations" => count, "local_tz" => Mcp.Health.tz()}
  end

  defp record(kind, params, caller) do
    Repo.transact(fn -> insert(kind, params, caller) end, mode: :immediate)
    |> notify_pending()
  end

  defp notify_pending({:ok, %{"operation" => operation, "mood" => row}} = result)
       when operation in ["inserted", "updated"] do
    if Enum.any?(row["label_normalizations"], &(&1["status"] == "pending")) do
      EnrichmentWorker.notify("mood", row["id"])
    end

    result
  end

  defp notify_pending(result), do: result

  defp insert(kind, params, caller) do
    with {:ok, observed_at} <- Observation.timestamp(params["observed_at"]),
         {:ok, request_id} <- Observation.request_id(params["client_request_id"]),
         {:ok, valence} <- Observation.number(params["valence"], 1, 9, "valence"),
         {:ok, arousal} <- Observation.number(params["arousal"], 1, 9, "arousal"),
         {:ok, stress} <- Observation.number(params["stress"], 0, 10, "stress"),
         {:ok, energy} <- Observation.number(params["energy"], 0, 10, "energy"),
         {:ok, labels} <- labels(params["labels"]),
         :ok <- require_signal(valence, arousal, stress, energy, labels),
         {:ok, basis} <- basis(kind, params["basis"]),
         {:ok, confidence} <- confidence(kind, params["confidence"]) do
      source = caller["source"]

      case find_by_request(source, request_id) do
        [row] ->
          result("existing", request_id, row)

        [] ->
          with {:ok, normalizations} <-
                 normalize_labels(labels, params["canonical_labels"], caller) do
            canonical_labels = Normalize.canonical_values(normalizations)
            local_date = Mcp.Health.local_date(observed_at)
            review_status = if kind == "reported", do: "confirmed", else: "unconfirmed"

            %{rows: inserted_rows} =
              Repo.query!(
                """
                INSERT INTO mood_observations
                  (source, source_event_id, recorded_by, connection_id, observed_at, local_date,
                   evidence_kind, basis, review_status, valence, arousal, stress, energy,
                   labels_json, notes, confidence, canonical_labels_json,
                   label_normalizations_json, normalization_review_count)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
                  valence,
                  arousal,
                  stress,
                  energy,
                  Jason.encode!(labels),
                  Observation.optional_text(params["notes"]),
                  confidence,
                  Jason.encode!(canonical_labels),
                  Jason.encode!(normalizations),
                  Normalize.review_count(normalizations)
                ]
              )

            if inserted_rows != [] do
              Terms.upsert_all("mood", Repo, normalizations, caller["recorded_by"])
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
      SELECT id FROM mood_observations
      WHERE normalization_review_count > 0 AND review_status <> 'rejected'
        AND EXISTS (
          SELECT 1 FROM json_each(CASE WHEN json_valid(label_normalizations_json)
                                       THEN label_normalizations_json ELSE '[]' END)
          WHERE type = 'object' AND value ->> 'status' = 'pending'
        )
      ORDER BY id LIMIT 100
      """)

    List.flatten(ids)
  end

  @doc false
  def pending_terminology(id) do
    case Repo.query!(
           """
           SELECT label_normalizations_json, connection_id, recorded_by FROM mood_observations
           WHERE id = ? AND normalization_review_count > 0 AND review_status <> 'rejected'
           """,
           [id]
         ).rows do
      [[json, connection_id, recorded_by]] ->
        entries = decode_list(json)
        labels = for %{"status" => "pending", "raw" => raw} <- entries, do: raw

        if labels != [],
          do: %{
            labels: labels,
            entries: entries,
            connection_id: connection_id,
            recorded_by: recorded_by
          }

      [] ->
        nil
    end
  end

  @doc false
  def apply_terminology(id, current, updates) do
    entries = Enum.map(current.entries, fn entry -> Map.get(updates, entry["raw_key"], entry) end)

    Repo.query!(
      """
      UPDATE mood_observations SET canonical_labels_json = ?, label_normalizations_json = ?,
        normalization_review_count = ?, updated_at = CAST(unixepoch('subsec')*1000 AS INTEGER)
      WHERE id = ?
      """,
      [
        Jason.encode!(Normalize.canonical_values(entries)),
        Jason.encode!(entries),
        Normalize.review_count(entries),
        id
      ]
    )
  end

  defp normalize_labels(labels, canonical_hints, caller) do
    inputs = term_inputs()

    Normalize.normalize("mood", labels, inputs.catalog, inputs.aliases,
      defer_llm: true,
      cache: inputs.cache,
      canonical_hints: canonical_hints,
      connection_id: caller["connection_id"]
    )
  end

  defp reviewed_normalizations(row, nil) do
    {:ok,
     %{
       canonical_json: row["canonical_labels_json"] || "[]",
       entries_json: row["label_normalizations_json"] || "[]",
       review_count: row["normalization_review_count"] || 0,
       term_entries: [],
       changed?: false
     }}
  end

  defp reviewed_normalizations(row, mappings) when is_map(mappings) do
    raw_labels = decode_list(row["labels_json"])
    existing_entries = decode_list(row["label_normalizations_json"])
    raw_by_key = Map.new(raw_labels, &{Observation.normalize_key(&1), &1})

    with {:ok, overrides} <- validate_owner_mappings(mappings, raw_by_key) do
      inputs = term_inputs()
      owner_canonicals = Enum.map(Map.values(overrides), &Normalize.canonical/1)
      catalog = Normalize.catalog_values("mood", owner_canonicals ++ inputs.catalog)
      revision = Normalize.catalog_revision(catalog)
      existing_by_key = Map.new(existing_entries, &{&1["raw_key"], &1})

      entries =
        Enum.map(raw_labels, fn raw ->
          key = Observation.normalize_key(raw)

          case overrides[key] do
            nil -> Map.get(existing_by_key, key, Normalize.fallback(raw, revision))
            canonical -> Normalize.owner(raw, canonical, revision)
          end
        end)

      term_entries =
        Enum.map(overrides, fn {key, canonical} ->
          Normalize.owner(raw_by_key[key], canonical, revision)
        end)

      canonical_json = entries |> Normalize.canonical_values() |> Jason.encode!()
      entries_json = Jason.encode!(entries)
      review_count = Normalize.review_count(entries)

      {:ok,
       %{
         canonical_json: canonical_json,
         entries_json: entries_json,
         review_count: review_count,
         term_entries: term_entries,
         changed?:
           canonical_json != (row["canonical_labels_json"] || "[]") or
             entries_json != (row["label_normalizations_json"] || "[]") or
             review_count != (row["normalization_review_count"] || 0)
       }}
    end
  end

  defp reviewed_normalizations(_row, _mappings),
    do: {:error, "canonical_labels must be an object mapping raw labels to canonical labels"}

  defp validate_owner_mappings(mappings, raw_by_key) do
    Enum.reduce_while(mappings, {:ok, %{}}, fn {raw, canonical}, {:ok, acc} ->
      key = Observation.normalize_key(to_string(raw))

      cond do
        not Map.has_key?(raw_by_key, key) ->
          {:halt, {:error, "canonical_labels contains unknown raw label: #{raw}"}}

        not is_binary(canonical) or String.trim(canonical) == "" ->
          {:halt, {:error, "canonical label for #{raw} must be a non-blank string"}}

        byte_size(canonical) > 100 ->
          {:halt, {:error, "canonical label for #{raw} must be at most 100 bytes"}}

        Observation.normalize_key(canonical) == "" ->
          {:halt, {:error, "canonical label for #{raw} must contain a letter or number"}}

        true ->
          {:cont, {:ok, Map.put(acc, key, canonical)}}
      end
    end)
  end

  defp term_inputs do
    "mood"
    |> Terms.list(Repo)
    |> Terms.inputs()
  end

  defp basis("reported", value),
    do: Observation.enum(value, @reported_bases, "explicit_statement", "basis")

  defp basis("observed", value),
    do: Observation.enum(value, @observed_bases, "conversation_inference", "basis")

  defp confidence("reported", _value), do: {:ok, nil}

  defp confidence("observed", value),
    do: Observation.number(value, 0, 1, "confidence", required: true)

  defp labels(nil), do: {:ok, []}

  defp labels(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1) do
      labels =
        values
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.reduce({[], MapSet.new()}, fn label, {acc, seen} ->
          key = Observation.normalize_key(label)

          if MapSet.member?(seen, key),
            do: {acc, seen},
            else: {[label | acc], MapSet.put(seen, key)}
        end)
        |> elem(0)
        |> Enum.reverse()

      cond do
        length(labels) > 12 ->
          {:error, "labels may contain at most 12 values"}

        Enum.any?(labels, &(byte_size(&1) > 50)) ->
          {:error, "each label must be at most 50 bytes"}

        Enum.any?(labels, &(Observation.normalize_key(&1) == "")) ->
          {:error, "each label must contain at least one letter or number"}

        true ->
          {:ok, labels}
      end
    else
      {:error, "labels must be a list of strings"}
    end
  end

  defp labels(_), do: {:error, "labels must be a list of strings"}

  defp require_signal(nil, nil, nil, nil, []),
    do: {:error, "provide at least one mood dimension or label"}

  defp require_signal(_valence, _arousal, _stress, _energy, _labels), do: :ok

  defp find_by_request(source, request_id) do
    Observation.query_maps(
      Repo,
      "SELECT * FROM mood_observations WHERE source = ? AND source_event_id = ?",
      [source, request_id]
    )
  end

  defp result(operation, request_id, row) do
    {:ok,
     %{
       "operation" => operation,
       "client_request_id" => request_id,
       "mood" => public_row(row)
     }}
  end

  defp public_row(row) do
    row
    |> Map.put("client_request_id", row["source_event_id"])
    |> Map.put("labels", decode_list(row["labels_json"]))
    |> Map.put("canonical_labels", decode_list(row["canonical_labels_json"]))
    |> Map.put("label_normalizations", public_normalizations(row))
    |> Map.drop([
      "source_event_id",
      "labels_json",
      "canonical_labels_json",
      "label_normalizations_json"
    ])
    |> drop_nulls()
  end

  defp public_normalizations(row) do
    for entry <- decode_list(row["label_normalizations_json"]) do
      case entry do
        %{"status" => status} ->
          %{entry | "status" => Normalize.visible_status(status, row["review_status"])}

        _ ->
          entry
      end
    end
  end

  defp decode_list(nil), do: []

  defp decode_list(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, values} when is_list(values) -> values
      _ -> []
    end
  end

  defp metric(rows, field) do
    values = rows |> Enum.map(& &1[field]) |> Enum.filter(&is_number/1)

    case values do
      [] ->
        nil

      _ ->
        %{
          "count" => length(values),
          "avg" => round2(Enum.sum(values) / length(values)),
          "min" => Enum.min(values),
          "max" => Enum.max(values)
        }
    end
  end

  defp label_counts(rows) do
    rows
    |> Enum.flat_map(& &1["canonical_labels"])
    |> Enum.frequencies()
    |> Enum.map(fn {label, count} -> %{"label" => label, "count" => count} end)
    |> Enum.sort_by(fn row -> {-row["count"], row["label"]} end)
  end

  defp round2(value), do: Float.round(value * 1.0, 2)
  defp drop_nulls(map), do: :maps.filter(fn _key, value -> value != nil end, map)

  defp clause(_sql, nil), do: nil
  defp clause(sql, value), do: {sql, [value]}
  defp normalization_clause(true), do: {"normalization_review_count > 0", []}
  defp normalization_clause(_), do: nil

  defp filters(clauses) do
    clauses = Enum.reject(clauses, &is_nil/1)

    case clauses do
      [] -> {"1", []}
      _ -> {Enum.map_join(clauses, " AND ", &elem(&1, 0)), Enum.flat_map(clauses, &elem(&1, 1))}
    end
  end
end
