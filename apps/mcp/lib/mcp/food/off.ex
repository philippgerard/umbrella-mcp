defmodule Mcp.Food.Off do
  @moduledoc """
  Open Food Facts client (ported from the earlier TypeScript server's `off.ts`). Barcode → product
  lookup over `Mcp.Finch`, with the `food_lookup_cache` in front. Results are
  plain string-keyed maps so they JSON round-trip through the cache losslessly.

  Nutriments are normalized to per-100g at ingest: sodium and caffeine are
  converted from OFF's g/100g to mg/100g; everything else is taken as-is.
  The body-parsing helpers (`nutriments_from_off/1`, `product_to_match/1`) are
  pure and unit-tested; only `product/1` touches the network.
  """
  alias Mcp.Food.Cache

  @base "https://world.openfoodfacts.org"
  @timeout 5_000
  @fields "code,product_name,generic_name,brands,nutriments,serving_quantity"

  @stopwords ~w(and or with in on a an the of to for by as at from into) |> MapSet.new()

  defp user_agent,
    do: Application.get_env(:mcp, :off_user_agent) || "mcp-umbrella/1.0 (food lookup)"

  @doc """
  Look up a product by barcode. Returns `%{"chosen" => match | nil,
  "match_score" => 0|1, "alternatives" => []}`. Network/parse failures degrade to
  an empty (no-chosen) result rather than raising.
  """
  def product(barcode) when is_binary(barcode) do
    key = Cache.cache_key("off", "product", barcode)

    case Cache.get(key) do
      nil ->
        result = fetch_product(barcode)
        # A real hit gets the long barcode TTL; a miss is cached briefly (search
        # TTL) so a not-yet-indexed code isn't re-fetched on every call.
        ttl = if result["chosen"], do: Cache.ttl_barcode(), else: Cache.ttl_search()
        Cache.put(key, result, ttl)
        result

      cached ->
        cached
    end
  end

  defp fetch_product(barcode) do
    url = "#{@base}/api/v2/product/#{URI.encode(barcode)}.json?fields=#{@fields}"

    headers = [{"user-agent", user_agent()}, {"accept", "application/json"}]

    case do_request(url, headers) do
      {:ok, s, rb} when s in 200..299 ->
        case Jason.decode(rb) do
          {:ok, %{"status" => 1, "product" => product}} ->
            case product_to_match(product) do
              nil -> empty()
              m -> %{"chosen" => m, "match_score" => 1, "alternatives" => []}
            end

          _ ->
            empty()
        end

      _ ->
        empty()
    end
  rescue
    _ -> empty()
  end

  @doc """
  Full-text search OFF. `opts` may carry `branded: true` (cache-suffixed) or
  `branded: false` (adds the categories tagtype hint). Returns a result map.
  """
  def search(terms, opts \\ []) when is_list(terms) do
    branded = Keyword.get(opts, :branded)
    query = Enum.join(terms, " ")
    key = Cache.cache_key("off", "search", query <> if(branded == true, do: ":branded", else: ""))

    case Cache.get(key) do
      nil ->
        result = fetch_search(query, branded)
        Cache.put(key, result, Cache.ttl_search())
        result

      cached ->
        cached
    end
  end

  defp fetch_search(query, branded) do
    params =
      %{"search_terms" => query, "page_size" => "5", "json" => "1", "fields" => @fields}
      |> then(fn p -> if branded == false, do: Map.put(p, "tagtype_0", "categories"), else: p end)
      |> then(fn p ->
        case Application.get_env(:mcp, :off_lang) do
          lang when is_binary(lang) and lang != "" -> Map.put(p, "lc", lang)
          _ -> p
        end
      end)

    url = "#{@base}/cgi/search.pl?#{URI.encode_query(params)}"
    headers = [{"user-agent", user_agent()}, {"accept", "application/json"}]

    case do_request(url, headers) do
      {:ok, s, rb} when s in 200..299 ->
        case Jason.decode(rb) do
          {:ok, %{"products" => products}} when is_list(products) -> rank_search(products, query)
          _ -> empty()
        end

      _ ->
        empty()
    end
  rescue
    _ -> empty()
  end

  # ── injectable HTTP ─────────────────────────────────────────────────────────
  # Every OFF GET routes through this dispatcher so tests can stub `:off_request`.
  defp do_request(url, headers) do
    fun = Application.get_env(:mcp, :off_request, &__MODULE__.default_request/2)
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

  @doc "Rank OFF search products against the query; returns a result map (chosen score is unclamped, per the upstream)."
  def rank_search(products, query) when is_list(products) do
    ranked =
      products
      |> Enum.map(&product_to_match/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(fn m ->
        {m,
         similarity_score("#{m["food_label"]} #{m["brand"] || ""}", query) *
           (0.5 + 0.5 * m["completeness"])}
      end)
      |> Enum.sort_by(fn {_m, s} -> s end, :desc)

    case ranked do
      [] ->
        empty()

      [{top, top_score} | rest] ->
        %{
          "chosen" => top,
          "match_score" => top_score,
          "alternatives" =>
            rest
            |> Enum.take(3)
            |> Enum.map(fn {m, s} -> Map.put(m, "_alt_score", min(1.0, s)) end)
        }
    end
  end

  @doc "Token-overlap similarity (no processed-modifier penalty for OFF)."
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
      base = if length(bw) <= 2, do: 0.7 * precision + 0.3 * jaccard, else: jaccard
      max(0.0, base + head_bonus)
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

  # ── pure parsing (testable) ─────────────────────────────────────────────────

  @doc "Build a per-100g nutriments map from OFF's `nutriments` object."
  def nutriments_from_off(nil), do: empty_nutrients()

  def nutriments_from_off(n) when is_map(n) do
    %{
      # Only `energy-kcal_100g` is reliably per-100g; the bare field is "as sold".
      "kcal_per_100g" => num_or_null(n["energy-kcal_100g"]),
      "protein_per_100g" => num_or_null(n["proteins_100g"]),
      "carbs_per_100g" => num_or_null(n["carbohydrates_100g"]),
      "fat_per_100g" => num_or_null(n["fat_100g"]),
      "sugar_per_100g" => num_or_null(n["sugars_100g"]),
      "fiber_per_100g" => num_or_null(n["fiber_100g"]),
      "sodium_per_100g" => g_to_mg(num_or_null(n["sodium_100g"])),
      "water_per_100g" => num_or_null(n["water_100g"]),
      # OFF stores caffeine in g/100g (e.g. 0.032 for Red Bull) → mg.
      "caffeine_per_100g" => g_to_mg(num_or_null(n["caffeine_100g"])),
      # OFF alcohol_100g is best-effort; treat as g/100g.
      "alcohol_per_100g" => num_or_null(n["alcohol_100g"])
    }
  end

  @doc "Build an OffMatch from an OFF product object, or nil if it has no kcal."
  def product_to_match(p) when is_map(p) do
    nutriments = nutriments_from_off(p["nutriments"])

    if nutriments["kcal_per_100g"] == nil do
      nil
    else
      %{
        "source" => "off",
        "source_ref" => "off:#{p["code"] || p["id"] || ""}",
        "data_type" => "Branded",
        "food_label" => p["product_name"] || p["generic_name"] || p["code"] || "unknown",
        "brand" => p["brands"],
        "nutriments" => nutriments,
        "completeness" => completeness(nutriments),
        # OFF serving_quantity is grams when present.
        "serving_g" => num_or_null(p["serving_quantity"])
      }
    end
  end

  @doc "Fraction of the four major macros (kcal/protein/carbs/fat) that are present."
  def completeness(n) do
    majors = ["kcal_per_100g", "protein_per_100g", "carbs_per_100g", "fat_per_100g"]
    present = Enum.count(majors, &(Map.get(n, &1) != nil))
    present / length(majors)
  end

  defp empty_nutrients do
    Map.new(
      ~w(kcal protein carbs fat sugar fiber sodium water caffeine alcohol),
      &{"#{&1}_per_100g", nil}
    )
  end

  defp g_to_mg(nil), do: nil
  defp g_to_mg(v), do: v * 1000

  @doc false
  def num_or_null(nil), do: nil
  def num_or_null(v) when is_number(v), do: v

  def num_or_null(v) when is_binary(v) do
    case Float.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  def num_or_null(_), do: nil
end
