defmodule Mcp.Food.Ciqual do
  @moduledoc """
  CIQUAL search (ported from the earlier TypeScript server's `ciqual.ts`, search path only). Queries
  the `ciqual_foods` table. The table holds rows only in a database adopted from
  the earlier implementation: this repository ships no CIQUAL data and no loader,
  so on a fresh install the lookup returns nothing. A small direct-lookup
  map sends common European staple names (pasta shapes, rice, bread) straight to
  the right `alim_code`, bypassing the noisy LIKE/score path; otherwise a two-pass
  `LIKE` (AND of tokens, then head-token fallback) feeds a similarity ranker.
  Results are string-keyed maps, cached in `food_lookup_cache`.
  """
  alias Mcp.Food.Cache
  alias Mcp.Repos.Food, as: Repo

  @cols "alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, " <>
          "carbs_per_100g, fat_per_100g, sugar_per_100g, fiber_per_100g, " <>
          "sodium_per_100g, water_per_100g, caffeine_per_100g, alcohol_per_100g"

  @stopwords ~w(and or with in on a an the of to for by as at from into) |> MapSet.new()

  # CIQUAL's set omits "flour" (vs USDA) — "wheat flour" is a legitimate staple here.
  @processed_modifiers ~w(dehydrated powder powdered dried concentrate concentrated
                          syrup extract puree paste instant reconstituted imitation
                          flavored flavor)
                       |> MapSet.new()

  # CIQUAL doesn't index common pasta/cuisine names — it groups them under generic
  # categories. Direct-map the most common LLM-canonical European names to alim_codes.
  @direct_lookup %{
    "spaghetti" => 9811,
    "spaghetti cooked" => 9811,
    "linguine" => 9811,
    "linguine cooked" => 9811,
    "fettuccine" => 9811,
    "penne" => 9811,
    "penne cooked" => 9811,
    "fusilli" => 9811,
    "rigatoni" => 9811,
    "macaroni" => 9811,
    "macaroni cooked" => 9811,
    "tagliatelle" => 9811,
    "farfalle" => 9811,
    "pasta" => 9811,
    "pasta cooked" => 9811,
    "noodles" => 9811,
    "rice cooked" => 9104,
    "white rice cooked" => 9104,
    "cooked rice" => 9104,
    "rice" => 9104,
    "brown rice cooked" => 9103,
    "bread" => 7002,
    "french bread" => 7002,
    "baguette" => 7002
  }

  @doc "Search CIQUAL for `terms` (joined). Returns a `%{\"chosen\",\"match_score\",\"alternatives\"}` map."
  def search(terms) when is_list(terms) do
    query = terms |> Enum.join(" ") |> String.trim()

    if query == "" do
      empty()
    else
      # The TS repurposes the 'off' cache namespace for ciqual; keep it so a warmed
      # adopted cache hits.
      key = Cache.cache_key("off", "search", "ciqual:#{query}")

      case Cache.get(key) do
        nil ->
          result = do_search(query)
          Cache.put(key, result, Cache.ttl_search())
          result

        cached ->
          cached
      end
    end
  end

  defp do_search(query) do
    case try_direct_lookup(query) do
      %{} = direct ->
        direct

      nil ->
        case tokenize(query) do
          [] -> empty()
          q_tokens -> rank(fetch_rows(q_tokens), query)
        end
    end
  end

  defp try_direct_lookup(query) do
    norm = query |> String.downcase() |> String.trim() |> String.replace(~r/[,.]/, "")

    case Map.get(@direct_lookup, norm) do
      nil ->
        nil

      code ->
        case Repo.query!("SELECT #{@cols} FROM ciqual_foods WHERE alim_code = ?", [code]) do
          %{rows: [row | _], columns: cols} ->
            case row_to_match(cols |> Enum.zip(row) |> Map.new()) do
              nil -> nil
              m -> %{"chosen" => m, "match_score" => 1, "alternatives" => []}
            end

          _ ->
            nil
        end
    end
  end

  # Two-pass: AND of the first 3 tokens (specific), then head-token only (permissive).
  defp fetch_rows(q_tokens) do
    use_tokens = Enum.take(q_tokens, 3)
    and_clause = use_tokens |> Enum.map_join(" AND ", fn _ -> "lower(food_label) LIKE ?" end)
    rows = fetch(and_clause, Enum.map(use_tokens, &"%#{&1}%"))

    if rows == [] and length(use_tokens) > 1 do
      fetch("lower(food_label) LIKE ?", ["%#{hd(use_tokens)}%"])
    else
      rows
    end
  end

  defp fetch(match_clause, params) do
    %{rows: rows, columns: cols} =
      Repo.query!("SELECT #{@cols} FROM ciqual_foods WHERE #{match_clause} LIMIT 50", params)

    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end

  defp rank(rows, query) do
    ranked =
      rows
      |> Enum.map(&row_to_match/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(fn m ->
        {m, similarity_score(m["food_label"], query) * (0.5 + 0.5 * m["completeness"])}
      end)
      |> Enum.sort_by(fn {_m, s} -> s end, :desc)

    case ranked do
      [] ->
        empty()

      [{top, top_score} | rest] ->
        %{
          "chosen" => top,
          "match_score" => min(1.0, top_score),
          "alternatives" =>
            rest
            |> Enum.take(3)
            |> Enum.map(fn {m, s} -> Map.put(m, "_alt_score", min(1.0, s)) end)
        }
    end
  end

  @doc "Build a CiqualMatch from a ciqual_foods row map, or nil if it has no kcal."
  def row_to_match(row) do
    if row["kcal_per_100g"] == nil do
      nil
    else
      nutriments =
        Map.new(
          ~w(kcal protein carbs fat sugar fiber sodium water caffeine alcohol),
          &{"#{&1}_per_100g", row["#{&1}_per_100g"]}
        )

      %{
        "source" => "ciqual",
        "source_ref" => "ciqual:#{row["alim_code"]}",
        "data_type" => row["food_group"] || "CIQUAL",
        "food_label" => row["food_label"],
        "brand" => nil,
        "nutriments" => nutriments,
        "completeness" => completeness(nutriments)
      }
    end
  end

  defp completeness(n) do
    majors = ["kcal_per_100g", "protein_per_100g", "carbs_per_100g", "fat_per_100g"]
    Enum.count(majors, &(Map.get(n, &1) != nil)) / length(majors)
  end

  @doc "Token-overlap similarity (label vs query) with head-noun bonus and processed-modifier penalty."
  def similarity_score(label, query) do
    lw = tokenize(label)
    qw = tokenize(query)

    if lw == [] or qw == [] do
      0.0
    else
      l_set = MapSet.new(lw)
      hits = Enum.count(qw, &MapSet.member?(l_set, &1))
      precision = hits / length(qw)
      union = MapSet.size(MapSet.union(l_set, MapSet.new(qw)))
      jaccard = hits / union
      head_bonus = if hd(qw) == hd(lw), do: 0.15, else: 0.0

      penalty =
        Enum.reduce(lw, 0.0, fn w, acc ->
          if MapSet.member?(@processed_modifiers, w) and w not in qw, do: acc + 0.15, else: acc
        end)

      base = if length(qw) <= 2, do: 0.7 * precision + 0.3 * jaccard, else: jaccard
      max(0.0, base + head_bonus - penalty)
    end
  end

  defp tokenize(s) do
    s
    |> String.downcase()
    |> String.split(~r/\W+/, trim: true)
    |> Enum.map(&stem/1)
    |> Enum.reject(&MapSet.member?(@stopwords, &1))
  end

  defp stem(w) do
    cond do
      String.length(w) > 4 and String.ends_with?(w, "es") -> String.slice(w, 0..-3//1)
      String.length(w) > 3 and String.ends_with?(w, "s") -> String.slice(w, 0..-2//1)
      true -> w
    end
  end

  defp empty, do: %{"chosen" => nil, "match_score" => 0, "alternatives" => []}
end
