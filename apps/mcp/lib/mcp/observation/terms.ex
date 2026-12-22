defmodule Mcp.Observation.Terms do
  @moduledoc false

  alias Mcp.Observation

  @fields ~w(
    canonical status suggestion method confidence model reason catalog_revision
    attempted_at retry_after
  )

  def list(kind, repo) when kind in ["symptom", "mood"] do
    Observation.query_maps(
      repo,
      "SELECT * FROM #{table(kind)} ORDER BY updated_at DESC, raw_key",
      []
    )
  end

  def inputs(rows) when is_list(rows) do
    accepted =
      Enum.filter(rows, &(&1["status"] == "accepted" and is_binary(&1["canonical"])))

    %{
      catalog: accepted |> Enum.map(& &1["canonical"]) |> Enum.uniq(),
      aliases: Map.new(accepted, &{&1["raw_key"], &1["canonical"]}),
      cache: Map.new(rows, &{&1["raw_key"], &1})
    }
  end

  def upsert_all(kind, repo, entries, updated_by) when is_list(entries) do
    Enum.each(entries, &upsert(kind, repo, &1, updated_by))
    :ok
  end

  def upsert(_kind, _repo, %{"status" => "pending"}, _updated_by), do: :ok

  def upsert(_kind, _repo, %{"method" => "deterministic"}, _updated_by), do: :ok

  def upsert(kind, repo, entry, updated_by) when kind in ["symptom", "mood"] do
    table = table(kind)

    repo.query!(
      """
      INSERT INTO #{table}
        (raw_key, raw_example, canonical, status, suggestion, method, confidence,
         model, reason, normalizer_version, catalog_revision, attempted_at,
         retry_after, updated_by)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(raw_key) DO UPDATE SET
        raw_example = excluded.raw_example,
        canonical = excluded.canonical,
        status = excluded.status,
        suggestion = excluded.suggestion,
        method = excluded.method,
        confidence = excluded.confidence,
        model = excluded.model,
        reason = excluded.reason,
        normalizer_version = excluded.normalizer_version,
        catalog_revision = excluded.catalog_revision,
        attempted_at = excluded.attempted_at,
        retry_after = excluded.retry_after,
        updated_by = excluded.updated_by,
        updated_at = CAST(unixepoch('subsec')*1000 AS INTEGER)
      WHERE excluded.method = 'owner'
         OR #{table}.status <> 'accepted'
         OR (
           excluded.status = 'accepted' AND
           CASE excluded.method
             WHEN 'caller_hint' THEN 3
             WHEN 'llm' THEN 2
             ELSE 1
           END >=
           CASE #{table}.method
             WHEN 'owner' THEN 4
             WHEN 'caller_hint' THEN 3
             WHEN 'llm' THEN 2
             ELSE 1
           END
         )
      """,
      [
        entry["raw_key"],
        entry["raw"],
        entry["canonical"],
        entry["status"],
        entry["suggestion"],
        entry["method"],
        entry["confidence"],
        entry["model"],
        entry["reason"],
        entry["version"],
        entry["catalog_revision"],
        entry["attempted_at"],
        entry["retry_after"],
        updated_by
      ]
    )

    :ok
  end

  def entry_from_row(row, raw) do
    @fields
    |> Map.new(&{&1, row[&1]})
    |> Map.put("version", row["normalizer_version"] || row["version"])
    |> Map.put("raw", raw)
    |> Map.put("raw_key", Observation.normalize_key(raw))
  end

  defp table("symptom"), do: "symptom_normalization_terms"
  defp table("mood"), do: "mood_normalization_terms"
end
