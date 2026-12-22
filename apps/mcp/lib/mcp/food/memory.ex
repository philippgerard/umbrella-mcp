defmodule Mcp.Food.Memory do
  @moduledoc """
  Personal food-memory lookup (ported from the earlier TypeScript server's `food-memory.ts`). A
  previously user-confirmed label→nutrition mapping short-circuits the provider
  lookups and the verifier in `resolve_item`. Conservative: only an EXACT
  normalized-label match hits, so "grilled chicken breast" and "chicken breast"
  stay distinct foods. (The confirm/upsert path lands with `confirm_item`.)
  """
  alias Mcp.Repos.Food, as: Repo

  @doc "Normalize a label to a Unicode-stable exact-match key."
  def normalize_label(label) when is_binary(label) do
    label
    |> String.normalize(:nfc)
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{M}\p{N}]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.normalize(:nfc)
  end

  def normalize_label(_), do: ""

  @doc "Fetch a food_memory row by normalized label as a string-keyed map, or nil."
  def get(label) do
    case normalize_label(label) do
      "" ->
        nil

      norm ->
        case fetch_by_key(norm) do
          nil -> fetch_legacy_match(label, norm)
          row -> verified_match(row, norm)
        end
    end
  end

  @doc """
  Upsert a user-confirmed label→per-100g mapping (ported from `food-memory.ts`
  `memoryPut`). `hit_count` increments on each confirmation; `typical_portion_*`
  are preserved when the new write omits them. Expects a string-keyed map:
  `food_label`, `nutrition_source`, `nutrition_source_ref`, `per100g` (per-100g
  columns), `typical_portion_g`, `typical_portion_desc`. A blank label is a no-op.
  Returns `{:error, :key_conflict}` instead of overwriting a legacy key that is
  already bound to a different canonicalized label.
  """
  def put(%{"food_label" => label} = w) do
    case normalize_label(label) do
      "" ->
        :ok

      norm ->
        guarded_put(w, label, norm)
    end
  end

  # Existing databases may contain keys produced by the former ASCII-only
  # normalizer. A legacy row is authoritative only when its original label
  # independently canonicalizes to the requested new key. Returning the new
  # key also prevents an ambiguous legacy key from propagating into source refs.
  defp fetch_legacy_match(label, norm) do
    legacy_key = legacy_normalize_label(label)

    if legacy_key != "" and legacy_key != norm do
      legacy_key
      |> fetch_by_key()
      |> verified_match(norm)
      |> case do
        nil -> nil
        row -> Map.put(row, "normalized_label", norm)
      end
    end
  end

  defp guarded_put(w, label, norm) do
    operation = fn ->
      case fetch_by_key(norm) do
        nil ->
          upsert(w, label, norm)

        row ->
          if verified_match(row, norm), do: upsert(w, label, norm), else: {:error, :key_conflict}
      end
    end

    if Repo.in_transaction?() do
      operation.()
    else
      case Repo.transaction(operation, mode: :immediate) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp upsert(w, label, norm) do
    per = w["per100g"] || %{}
    now = System.system_time(:millisecond)

    Repo.query!(
      """
      INSERT INTO food_memory (
        normalized_label, food_label, nutrition_source, nutrition_source_ref,
        kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g,
        sugar_per_100g, fiber_per_100g, sodium_per_100g, water_per_100g,
        caffeine_per_100g, alcohol_per_100g,
        typical_portion_g, typical_portion_desc, hit_count, last_confirmed_at, created_at
      ) VALUES (?,?,?,?, ?,?,?,?, ?,?,?,?,?,?, ?,?, 1, ?, ?)
      ON CONFLICT(normalized_label) DO UPDATE SET
        food_label = excluded.food_label,
        nutrition_source = excluded.nutrition_source,
        nutrition_source_ref = excluded.nutrition_source_ref,
        kcal_per_100g = excluded.kcal_per_100g,
        protein_per_100g = excluded.protein_per_100g,
        carbs_per_100g = excluded.carbs_per_100g,
        fat_per_100g = excluded.fat_per_100g,
        sugar_per_100g = excluded.sugar_per_100g,
        fiber_per_100g = excluded.fiber_per_100g,
        sodium_per_100g = excluded.sodium_per_100g,
        water_per_100g = excluded.water_per_100g,
        caffeine_per_100g = excluded.caffeine_per_100g,
        alcohol_per_100g = excluded.alcohol_per_100g,
        typical_portion_g = COALESCE(excluded.typical_portion_g, food_memory.typical_portion_g),
        typical_portion_desc = COALESCE(excluded.typical_portion_desc, food_memory.typical_portion_desc),
        hit_count = food_memory.hit_count + 1,
        last_confirmed_at = excluded.last_confirmed_at
      """,
      [
        norm,
        label,
        w["nutrition_source"],
        w["nutrition_source_ref"],
        per["kcal_per_100g"],
        per["protein_per_100g"],
        per["carbs_per_100g"],
        per["fat_per_100g"],
        per["sugar_per_100g"],
        per["fiber_per_100g"],
        per["sodium_per_100g"],
        per["water_per_100g"],
        per["caffeine_per_100g"],
        per["alcohol_per_100g"],
        w["typical_portion_g"],
        w["typical_portion_desc"],
        now,
        now
      ]
    )

    :ok
  end

  defp fetch_by_key(key) do
    case Repo.query!("SELECT * FROM food_memory WHERE normalized_label = ?", [key]) do
      %{rows: [row | _], columns: cols} -> cols |> Enum.zip(row) |> Map.new()
      _ -> nil
    end
  end

  defp verified_match(nil, _requested_key), do: nil

  defp verified_match(%{"food_label" => stored_label} = row, requested_key) do
    if normalize_label(stored_label) == requested_key, do: row
  end

  defp verified_match(_row, _requested_key), do: nil

  defp legacy_normalize_label(label) when is_binary(label) do
    label
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9 ]+/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end
end
