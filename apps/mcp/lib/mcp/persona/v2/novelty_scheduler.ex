defmodule Mcp.Persona.V2.NoveltyScheduler do
  @moduledoc """
  Deterministic, catalog-order-independent selection for Persona V2 facets.

  Selection uses deterministic weighted-fair scoring over recent persisted
  facet and pair usage. Catalog weights, soft compatibility, and numeric
  episode biases influence that score without weakening hard eligibility or
  cooldowns. The same facet value is avoided for two generated days, and exact
  recipes are avoided for thirty calendar days. Hash ranking is applied only
  after eligibility and scoring, so rejected candidates do not transfer
  probability to a neighboring catalog entry.
  """

  alias Mcp.Persona.V2.Catalog

  @scheduler_version "novelty-v2"
  @exact_cooldown_days 30
  @history_days 90
  @usage_window 28
  @pair_window 14
  @facet_cooldown 2
  @max_attempts 32
  @pair_penalty 0.08
  @recent_penalty 0.03
  @soft_compatibility_strength 1.5
  @minimum_effective_weight 0.10

  def version, do: @scheduler_version

  @doc """
  Select and materialize one trusted facet per catalog category.

  `history` is a list of persisted composition maps with `local_date` and
  `facets`. The returned facets contain the exact selected text and instruction
  variants so later catalog changes cannot rewrite a day.
  """
  def select(agent_id, %Date{} = date, profile, history, episode \\ %{}) do
    seed =
      digest(
        Enum.join(
          [
            "persona-v2",
            @scheduler_version,
            Catalog.catalog_version(),
            Catalog.profile_version(),
            profile["profile_version"],
            agent_id,
            Date.to_iso8601(date)
          ],
          "|"
        )
      )

    history = normalize_history(history, date)
    recent_fingerprints = recent_fingerprints(history, date, @exact_cooldown_days)

    {selected, attempt} =
      Enum.reduce_while(0..@max_attempts, nil, fn attempt, _acc ->
        case select_attempt(
               seed,
               attempt,
               profile,
               history,
               episode,
               recent_fingerprints
             ) do
          {:ok, facets} ->
            fingerprint = fingerprint(facets)

            if MapSet.member?(recent_fingerprints, fingerprint) do
              {:cont, nil}
            else
              {:halt, {facets, attempt}}
            end

          :error ->
            {:cont, nil}
        end
      end) || raise "Persona V2 catalog has no safe facet composition"

    facets =
      Enum.map(selected, fn facet ->
        materialize_variants(facet, seed, attempt, history)
      end)
      |> sort_facets()

    %{
      "facets" => facets,
      "fingerprint" => fingerprint(facets),
      "trace" => %{
        "scheduler_version" => @scheduler_version,
        "history_days_considered" => length(history),
        "selection_attempt" => attempt,
        "exact_cooldown_relaxed" => false,
        "facet_codes" => Map.new(facets, &{&1["category"], &1["code"]})
      }
    }
  end

  @doc "Stable fingerprint for a full facet recipe."
  def fingerprint(facets) when is_list(facets) do
    facets
    |> Enum.map(&{&1["category"], &1["code"]})
    |> Enum.sort()
    |> Enum.map_join("|", fn {category, code} -> "#{category}=#{code}" end)
    |> digest()
  end

  defp select_attempt(seed, attempt, profile, history, episode, recent_fingerprints) do
    categories = Catalog.categories()

    categories
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {category, index}, {:ok, selected} ->
      final_category? = index == length(categories) - 1

      case choose_facet(
             category,
             selected,
             seed,
             attempt,
             profile,
             history,
             episode,
             recent_fingerprints,
             final_category?
           ) do
        nil -> {:halt, :error}
        facet -> {:cont, {:ok, [facet | selected]}}
      end
    end)
    |> case do
      {:ok, facets} -> {:ok, sort_facets(facets)}
      :error -> :error
    end
  end

  defp choose_facet(
         category,
         selected,
         seed,
         attempt,
         profile,
         history,
         episode,
         recent_fingerprints,
         final_category?
       ) do
    safe =
      category
      |> Catalog.facets()
      |> Enum.filter(&Catalog.allowed_for_profile?(&1, profile))
      |> Enum.filter(&(Catalog.compatible?([&1 | selected]) and allowed_in_episode?(&1, episode)))
      |> Enum.reject(fn facet ->
        final_category? and
          MapSet.member?(recent_fingerprints, fingerprint([facet | selected]))
      end)

    candidates =
      safe
      |> reject_recent_codes(category, history, @facet_cooldown)
      |> Enum.map(&{selection_score(&1, selected, history, episode), &1})
      |> Enum.sort_by(fn {score, facet} ->
        {score, rank(seed, category, facet["code"], attempt)}
      end)

    case candidates do
      [] ->
        nil

      [{_score, facet} | _rest] when attempt == 0 ->
        facet

      candidates ->
        candidates
        |> Enum.at(retry_index(seed, category, attempt, length(candidates)))
        |> elem(1)
    end
  end

  defp allowed_in_episode?(_facet, episode) when map_size(episode) == 0, do: true

  defp allowed_in_episode?(facet, episode) do
    Catalog.allowed_in_episode?(facet, episode["code"], episode["stage_code"])
  end

  defp reject_recent_codes(candidates, _category, _history, 0), do: candidates

  defp reject_recent_codes(candidates, category, history, cooldown) do
    recent_codes =
      history
      |> Enum.take(cooldown)
      |> Enum.flat_map(& &1["facets"])
      |> Enum.filter(&(&1["category"] == category))
      |> MapSet.new(& &1["code"])

    Enum.reject(candidates, &MapSet.member?(recent_codes, &1["code"]))
  end

  defp selection_score(facet, selected, history, episode) do
    usage =
      history
      |> Enum.take(@usage_window)
      |> Enum.count(fn day -> has_code?(day, facet["code"]) end)

    pair_usage =
      Enum.reduce(selected, 0, fn selected_facet, count ->
        count +
          (history
           |> Enum.take(@pair_window)
           |> Enum.count(fn day ->
             has_code?(day, facet["code"]) and has_code?(day, selected_facet["code"])
           end))
      end)

    recent_penalty =
      history
      |> Enum.take(7)
      |> Enum.with_index(1)
      |> Enum.find_value(0, fn {day, age} ->
        if has_code?(day, facet["code"]), do: max(8 - age, 1), else: nil
      end)

    episode_biases = Map.get(episode, "bias_codes", %{})

    episode_bias =
      if is_map(episode_biases), do: number(episode_biases[facet["code"]]), else: 0.0

    compatibility_score = soft_compatibility_score([facet | selected])
    effective_weight = max(number(facet["weight"], 1.0) + episode_bias, @minimum_effective_weight)

    score =
      usage / effective_weight +
        pair_usage * @pair_penalty +
        recent_penalty * @recent_penalty -
        compatibility_score * @soft_compatibility_strength

    round(score * 1_000)
  end

  defp soft_compatibility_score(facets) do
    tags =
      facets
      |> Enum.flat_map(&(&1["tags"] || []))
      |> MapSet.new()

    codes = facets |> Enum.map(& &1["code"]) |> MapSet.new()

    compatibility = Catalog.compatibility()

    compatibility
    |> Map.fetch!("soft_rules")
    |> Enum.reduce(0.0, fn rule, score ->
      required_tags = rule["required_tags"] || []
      any_codes = rule["required_codes_any"] || []

      tags_match? = Enum.all?(required_tags, &MapSet.member?(tags, &1))
      codes_match? = any_codes == [] or Enum.any?(any_codes, &MapSet.member?(codes, &1))

      if tags_match? and codes_match?, do: score + number(rule["score"]), else: score
    end)
    |> min(number(compatibility["soft_score_cap"], 0.25))
    |> max(-number(compatibility["soft_score_cap"], 0.25))
  end

  defp has_code?(day, code), do: Enum.any?(day["facets"], &(&1["code"] == code))

  defp materialize_variants(facet, seed, attempt, history) do
    recent_same_code =
      history
      |> Enum.flat_map(& &1["facets"])
      |> Enum.find(&(&1["code"] == facet["code"]))

    {text_variant, text_id} =
      choose_variant(
        facet["texts"],
        Map.get(recent_same_code || %{}, "text_variant_id"),
        seed,
        "#{facet["category"]}:#{facet["code"]}:text",
        attempt
      )

    text =
      if is_map(text_variant),
        do: text_variant["self_report"],
        else: text_variant

    headline =
      if is_map(text_variant),
        do: text_variant["headline"],
        else: facet["label"]

    {instruction, instruction_id} =
      choose_variant(
        facet["instructions"],
        Map.get(recent_same_code || %{}, "instruction_variant_id"),
        seed,
        "#{facet["category"]}:#{facet["code"]}:instruction",
        attempt
      )

    facet
    |> Map.drop(["texts", "instructions"])
    |> Map.merge(%{
      "headline" => headline,
      "text" => text,
      "text_variant_id" => text_id,
      "instruction" => instruction,
      "instruction_variant_id" => instruction_id
    })
  end

  defp choose_variant(variants, previous_id, seed, label, attempt) do
    candidates =
      variants
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(&{variant_id(&1), &1})

    candidates =
      case Enum.reject(candidates, fn {id, _text} -> id == previous_id end) do
        [] -> candidates
        remaining -> remaining
      end

    {id, text} = Enum.min_by(candidates, fn {id, _text} -> rank(seed, label, id, attempt) end)
    {text, id}
  end

  defp recent_fingerprints(history, date, days) do
    earliest = Date.add(date, -days)

    history
    |> Enum.filter(&(Date.compare(&1["date"], earliest) in [:gt, :eq]))
    |> Enum.map(&(&1["fingerprint"] || fingerprint(&1["facets"])))
    |> MapSet.new()
  end

  defp normalize_history(history, date) do
    earliest = Date.add(date, -@history_days)

    history
    |> Enum.map(fn day ->
      parsed_date =
        case day["local_date"] || day[:local_date] do
          %Date{} = value -> value
          value when is_binary(value) -> Date.from_iso8601!(value)
        end

      %{
        "date" => parsed_date,
        "local_date" => Date.to_iso8601(parsed_date),
        "facets" => day["facets"] || day[:facets] || [],
        "fingerprint" => day["fingerprint"] || day[:fingerprint]
      }
    end)
    |> Enum.filter(fn day ->
      Date.compare(day["date"], date) == :lt and
        Date.compare(day["date"], earliest) in [:gt, :eq]
    end)
    |> Enum.sort_by(& &1["local_date"], :desc)
  end

  defp sort_facets(facets) do
    category_order = Catalog.categories() |> Enum.with_index() |> Map.new()
    Enum.sort_by(facets, &Map.fetch!(category_order, &1["category"]))
  end

  defp variant_id(%{"code" => code}) when is_binary(code), do: code
  defp variant_id(value) when is_binary(value), do: digest(value) |> binary_part(0, 12)

  defp rank(seed, namespace, code, attempt),
    do: digest("#{seed}|#{namespace}|#{code}|#{attempt}")

  defp retry_index(seed, category, attempt, count) do
    <<value::unsigned-integer-size(64), _::binary>> =
      :crypto.hash(:sha256, "#{seed}|retry|#{category}|#{attempt}")

    rem(value, count)
  end

  defp digest(value),
    do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp number(value, _default \\ 0.0)
  defp number(value, _default) when is_integer(value), do: value * 1.0
  defp number(value, _default) when is_float(value), do: value
  defp number(_value, default), do: default
end
