defmodule Mcp.Food.Usda do
  @moduledoc """
  USDA FoodData Central client (ported from the earlier TypeScript server's `usda.ts`). Full-text
  `/foods/search` over `Mcp.Finch`, cached in `food_lookup_cache`. Branded vs
  generic (Foundation / SR Legacy) is a data-type switch. Fail-closed: with no
  `USDA_API_KEY` configured it returns an empty result rather than calling out.

  FDC's `/foods/search` already reports nutrient amounts per 100g for every data
  type, so no serving-size normalization is needed here. The ranking + body
  parsing helpers are pure and unit-tested; only `search/2` touches the network.
  """
  alias Mcp.Food.Cache
  alias Mcp.Food.Off

  @base "https://api.nal.usda.gov/fdc/v1"
  @timeout 6_000

  # FDC nutrient ids (https://fdc.nal.usda.gov). kcal has alternate energy fields
  # (2047/2048) in some datasets.
  @nutrient_ids %{
    kcal: [1008, 2047, 2048],
    protein: [1003],
    carbs: [1005],
    fat: [1004],
    sugar: [2000],
    fiber: [1079],
    sodium: [1093],
    water: [1051],
    caffeine: [1057],
    alcohol: [1018]
  }

  @stopwords ~w(and or with in on a an the of to for by as at from into) |> MapSet.new()

  @processed_modifiers ~w(dehydrated powder powdered dried concentrate concentrated
                          syrup extract puree paste flour instant reconstituted
                          imitation flavored flavor)
                       |> MapSet.new()

  defp api_key, do: Application.get_env(:mcp, :usda_api_key)

  @doc """
  Search USDA FDC. `terms` is a list joined by spaces; `opts` may carry
  `branded: true` (Branded data type) or the default generic (Foundation/SR
  Legacy). Returns `%{"chosen" => match | nil, "match_score" => float,
  "alternatives" => [match]}`.
  """
  def search(terms, opts \\ []) when is_list(terms) do
    branded = Keyword.get(opts, :branded, false)
    query = terms |> Enum.join(" ")

    case api_key() do
      key when is_binary(key) and key != "" ->
        cache_key =
          Cache.cache_key(
            "usda",
            "search",
            query <> if(branded, do: ":branded", else: ":generic")
          )

        case Cache.get(cache_key) do
          nil ->
            result = fetch_search(key, query, branded)
            Cache.put(cache_key, result, Cache.ttl_search())
            result

          cached ->
            cached
        end

      _ ->
        empty()
    end
  end

  defp fetch_search(key, query, branded) do
    data_types = if branded, do: "Branded", else: "Foundation,SR Legacy"

    qs =
      URI.encode_query(%{
        "api_key" => key,
        "query" => query,
        "pageSize" => "8",
        "dataType" => data_types
      })

    case do_request("#{@base}/foods/search?#{qs}", [{"accept", "application/json"}]) do
      {:ok, s, rb} when s in 200..299 ->
        case Jason.decode(rb) do
          {:ok, %{"foods" => foods}} when is_list(foods) -> rank(foods, query)
          _ -> empty()
        end

      _ ->
        empty()
    end
  rescue
    _ -> empty()
  end

  # ── injectable HTTP ─────────────────────────────────────────────────────────
  # The FDC GET routes through this dispatcher so tests can stub `:usda_request`.
  defp do_request(url, headers) do
    fun = Application.get_env(:mcp, :usda_request, &__MODULE__.default_request/2)
    fun.(url, headers)
  end

  @doc false
  def default_request(url, headers) do
    req = Finch.build(:get, url, headers)

    case Finch.request(req, Mcp.Finch, receive_timeout: @timeout) do
      {:ok, %Finch.Response{status: s, body: b}} -> {:ok, s, b}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end

  defp empty, do: %{"chosen" => nil, "match_score" => 0, "alternatives" => []}

  # ── pure ranking + parsing (testable) ───────────────────────────────────────

  @doc "Rank USDA `/foods/search` results against the query; returns a UsdaResult map."
  def rank(foods, query) when is_list(foods) do
    candidates = foods |> Enum.map(&food_to_match/1) |> Enum.reject(&is_nil/1)

    ranked =
      candidates
      |> Enum.map(fn m ->
        sim = similarity_score("#{m["food_label"]} #{m["brand"] || ""}", query)
        type_boost = if m["data_type"] in ["Foundation", "SR Legacy"], do: 1.2, else: 1.0
        {m, sim * (0.5 + 0.5 * m["completeness"]) * type_boost}
      end)
      |> Enum.sort_by(fn {_m, score} -> score end, :desc)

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
            |> Enum.map(fn {m, score} -> Map.put(m, "_alt_score", min(1.0, score)) end)
        }
    end
  end

  @doc "Build a UsdaMatch from an FDC food object, or nil if it has no kcal."
  def food_to_match(food) when is_map(food) do
    n = %{
      "kcal_per_100g" => get_nutrient(food, @nutrient_ids.kcal),
      "protein_per_100g" => get_nutrient(food, @nutrient_ids.protein),
      "carbs_per_100g" => get_nutrient(food, @nutrient_ids.carbs),
      "fat_per_100g" => get_nutrient(food, @nutrient_ids.fat),
      "sugar_per_100g" => get_nutrient(food, @nutrient_ids.sugar),
      "fiber_per_100g" => get_nutrient(food, @nutrient_ids.fiber),
      "sodium_per_100g" => get_nutrient(food, @nutrient_ids.sodium),
      "water_per_100g" => get_nutrient(food, @nutrient_ids.water),
      "caffeine_per_100g" => get_nutrient(food, @nutrient_ids.caffeine),
      "alcohol_per_100g" => get_nutrient(food, @nutrient_ids.alcohol)
    }

    if n["kcal_per_100g"] == nil do
      nil
    else
      s_unit = (food["servingSizeUnit"] || "") |> String.downcase()
      s_val = Off.num_or_null(food["servingSize"])
      serving_g = if s_unit in ["g", "ml"] and is_number(s_val), do: s_val, else: nil

      %{
        "source" => "usda",
        "source_ref" => "usda:#{food["fdcId"]}",
        "data_type" => food["dataType"] || "Unknown",
        "food_label" => food["description"] || food["lowercaseDescription"] || "unknown",
        "brand" => food["brandName"] || food["brandOwner"],
        "nutriments" => n,
        "completeness" => Off.completeness(n),
        "serving_g" => serving_g
      }
    end
  end

  @doc "Pull a nutrient amount from an FDC food by its nutrient id(s)."
  def get_nutrient(food, ids) do
    nutrients = food["foodNutrients"] || []

    Enum.find_value(nutrients, fn nut ->
      id = get_in(nut, ["nutrient", "id"]) || nut["nutrientId"]

      if id in ids do
        v = nut["amount"] || nut["value"]
        if is_number(v), do: v
      end
    end)
  end

  @doc "Token-overlap similarity in [0,1] with a head-noun bonus and processed-modifier penalty."
  def similarity_score(a, b) do
    aw = tokenize(a)
    bw = tokenize(b)

    if aw == [] or bw == [] do
      0.0
    else
      a_set = MapSet.new(aw)
      hits = Enum.count(bw, &MapSet.member?(a_set, &1))
      precision = hits / length(bw)
      union = MapSet.size(MapSet.union(a_set, MapSet.new(bw)))
      jaccard = hits / union
      head_bonus = if hd(bw) == hd(aw), do: 0.15, else: 0.0

      penalty =
        Enum.reduce(aw, 0.0, fn w, acc ->
          if MapSet.member?(@processed_modifiers, w) and w not in bw, do: acc + 0.15, else: acc
        end)

      base = if length(bw) <= 2, do: 0.7 * precision + 0.3 * jaccard, else: jaccard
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
end
