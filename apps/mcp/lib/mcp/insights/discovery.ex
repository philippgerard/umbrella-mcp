defmodule Mcp.Insights.Discovery do
  @moduledoc """
  Deterministic discovery over the daily Insights feature matrix.

  Discovery is deliberately conservative. It tests only code-declared
  factor/outcome directions and lags, never fills missing observations with
  zero, applies a Benjamini-Hochberg correction across the scan, requires
  Pearson and Spearman to agree, checks both chronological halves, removes
  weekday/season/travel group means, and uses a deterministic seven-day block
  bootstrap before assigning an evidence state.

  The returned maps contain aggregate evidence only. Raw mood notes, symptom
  text, track names, and coordinates never enter this module or the persisted
  pattern payload.
  """

  @algorithm_version 1
  @min_pairs 30
  @min_binary_group 10
  @min_abs_r 0.2
  @min_half_abs_r 0.1
  @max_q 0.1
  @bootstrap_samples 240
  @block_size 7

  @doc "Scan a normalized feature matrix and return ranked aggregate candidates."
  def scan(matrix, opts \\ [])

  def scan(matrix, opts) when is_map(matrix) do
    min_pairs = Keyword.get(opts, :min_pairs, @min_pairs)
    definitions = normalize_definitions(value(matrix, "definitions", %{}))
    days = normalize_days(value(matrix, "days", []))
    day_map = Map.new(days, &{&1.date, &1})

    tested =
      for factor <- definitions,
          factor?(factor),
          outcome <- definitions,
          outcome?(outcome),
          factor.id != outcome.id,
          lag <- allowed_lags(factor, outcome),
          reduce: [] do
        acc ->
          case evaluate(day_map, factor, outcome, lag, min_pairs) do
            nil -> acc
            result -> [result | acc]
          end
      end
      |> Enum.reverse()
      |> attach_q_values()

    tested
    |> Enum.filter(&candidate?/1)
    |> Enum.map(&finish_candidate(&1, matrix))
    |> Enum.sort_by(fn result ->
      {-evidence_rank(result["evidence_state"]), result["q_value"], -abs(result["spearman_r"]),
       result["factor"], result["outcome"], result["lag_days"]}
    end)
  end

  def scan(_matrix, _opts), do: []

  defp evaluate(day_map, factor, outcome, lag, min_pairs) do
    pairs = pair(day_map, factor.id, outcome.id, lag)

    if length(pairs) < min_pairs or not valid_groups?(pairs, factor.kind) do
      nil
    else
      xs = Enum.map(pairs, & &1.factor)
      ys = Enum.map(pairs, & &1.outcome)
      pearson = pearson(xs, ys)
      spearman = spearman(xs, ys)
      {first_r, second_r} = half_correlations(pairs)
      adjusted_r = adjusted_spearman(pairs, factor.id)

      %{
        factor: factor,
        outcome: outcome,
        lag: lag,
        pairs: pairs,
        n: length(pairs),
        pearson: pearson,
        spearman: spearman,
        adjusted_r: adjusted_r,
        first_half_r: first_r,
        second_half_r: second_r,
        p_value: fisher_p_value(spearman, length(pairs))
      }
    end
  end

  defp candidate?(result) do
    result.q_value <= @max_q and
      meaningful?(result.pearson) and
      meaningful?(result.spearman) and
      same_direction?(result.pearson, result.spearman) and
      stable_half?(result.first_half_r, result.spearman) and
      stable_half?(result.second_half_r, result.spearman) and
      same_direction?(result.adjusted_r, result.spearman)
  end

  defp finish_candidate(result, matrix) do
    bootstrap_ci = block_bootstrap_ci(result.pairs, result.fingerprint_seed)
    state = evidence_state(result, bootstrap_ci)
    direction = if result.spearman > 0, do: "positive", else: "negative"
    groups = group_stats(result.pairs, result.factor.kind)
    factor_sources = sources(result.pairs, :factor_source)
    outcome_sources = sources(result.pairs, :outcome_source)

    %{
      "algorithm_version" => @algorithm_version,
      "fingerprint" =>
        fingerprint(
          result.factor.id,
          result.outcome.id,
          result.lag,
          factor_sources,
          outcome_sources
        ),
      "factor" => result.factor.id,
      "factor_domain" => result.factor.domain,
      "factor_label" => result.factor.label,
      "outcome" => result.outcome.id,
      "outcome_domain" => result.outcome.domain,
      "outcome_label" => result.outcome.label,
      "lag_days" => result.lag,
      "direction" => direction,
      "evidence_state" => state,
      "n" => result.n,
      "pearson_r" => round4(result.pearson),
      "spearman_r" => round4(result.spearman),
      "adjusted_spearman_r" => round4(result.adjusted_r),
      "first_half_spearman_r" => round4(result.first_half_r),
      "second_half_spearman_r" => round4(result.second_half_r),
      "block_bootstrap_ci95" => Enum.map(bootstrap_ci, &round4/1),
      "p_value" => round6(result.p_value),
      "q_value" => round6(result.q_value),
      "from" => value(matrix, "from", first_date(result.pairs)),
      "to" => value(matrix, "to", last_date(result.pairs)),
      "coverage" => round4(result.n / max(map_size(normalize_day_map(matrix)), 1)),
      "factor_sources" => factor_sources,
      "outcome_sources" => outcome_sources,
      "sources_skipped" => value(matrix, "sources_skipped", []),
      "summary" => summary(result.factor, result.outcome, result.lag, direction),
      "groups" => groups
    }
    |> drop_nil()
  end

  # ── matrix normalization and pairing ───────────────────────────────────────

  defp normalize_definitions(definitions) when is_map(definitions) do
    Enum.map(definitions, fn {id, definition} -> definition_record(definition, to_string(id)) end)
  end

  defp normalize_definitions(definitions) when is_list(definitions) do
    Enum.map(definitions, &definition_record(&1, nil))
  end

  defp normalize_definitions(_definitions), do: []

  defp definition_record(definition, fallback_id) do
    id = to_string(value(definition, "id", fallback_id || ""))
    role = value(definition, "role", nil)
    roles = value(definition, "roles", if(role, do: [role], else: []))

    %{
      id: id,
      domain: to_string(value(definition, "domain", domain(id))),
      label: to_string(value(definition, "label", humanize(id))),
      kind: to_string(value(definition, "kind", "continuous")),
      roles: Enum.map(List.wrap(roles), &to_string/1),
      alignment: to_string(value(definition, "alignment", "calendar_day")),
      allowed_lags: value(definition, "allowed_lags", nil)
    }
  end

  defp normalize_days(days) when is_list(days) do
    days
    |> Enum.flat_map(fn day ->
      case date(value(day, "date", nil)) do
        nil -> []
        parsed -> [%{date: parsed, values: feature_values(day)}]
      end
    end)
    |> Enum.sort_by(& &1.date, Date)
  end

  defp normalize_days(_days), do: []

  defp normalize_day_map(matrix) do
    matrix
    |> value("days", [])
    |> normalize_days()
    |> Map.new(&{&1.date, &1})
  end

  defp feature_values(day) do
    nested = value(day, "features", nil)

    cond do
      is_map(nested) -> nested
      is_map(day) -> Map.drop(day, ["date", :date, "features", :features])
      true -> %{}
    end
  end

  defp pair(day_map, factor_id, outcome_id, lag) do
    day_map
    |> Enum.sort_by(fn {date, _day} -> date end, Date)
    |> Enum.flat_map(fn {date, day} ->
      outcome_day = Map.get(day_map, Date.add(date, lag))

      factor_entry =
        Map.get(day.values, factor_id) || Map.get(day.values, existing_atom(factor_id))

      outcome_entry =
        outcome_day &&
          (Map.get(outcome_day.values, outcome_id) ||
             Map.get(outcome_day.values, existing_atom(outcome_id)))

      factor = numeric_value(factor_entry)
      outcome = numeric_value(outcome_entry)

      if is_number(factor) and is_number(outcome) do
        [
          %{
            date: date,
            factor: factor * 1.0,
            outcome: outcome * 1.0,
            travel: numeric_value(Map.get(day.values, "location.travel_day")),
            factor_source: source(factor_entry),
            outcome_source: source(outcome_entry)
          }
        ]
      else
        []
      end
    end)
  end

  defp numeric_value(value) when is_number(value), do: value
  defp numeric_value(value) when is_map(value), do: value(value, "value", nil)
  defp numeric_value(_value), do: nil

  defp source(value) when is_map(value), do: value(value, "source", nil)
  defp source(_value), do: nil

  defp factor?(definition), do: "factor" in definition.roles
  defp outcome?(definition), do: "outcome" in definition.roles

  defp allowed_lags(factor, outcome) do
    lags =
      case factor.allowed_lags do
        declared when is_list(declared) ->
          Enum.filter(declared, &(is_integer(&1) and &1 >= 0 and &1 <= 7))

        _when_missing ->
          [0, 1]
      end

    # A wake-day biometric describes the night that ended that morning. A
    # calendar-day exposure on d therefore cannot affect the wake-day outcome
    # already observed on d; its earliest semantically valid outcome is d+1.
    case {factor.alignment, outcome.alignment} do
      {"calendar_day", "wake_day"} -> Enum.filter(lags, &(&1 >= 1))
      _other -> lags
    end
  end

  # ── statistical guards ─────────────────────────────────────────────────────

  defp valid_groups?(pairs, "binary") do
    {on, off} = Enum.split_with(pairs, &(&1.factor > 0))
    length(on) >= @min_binary_group and length(off) >= @min_binary_group
  end

  defp valid_groups?(_pairs, _kind), do: true

  defp pearson(xs, ys) when length(xs) == length(ys) and length(xs) >= 3 do
    n = length(xs)
    mean_x = Enum.sum(xs) / n
    mean_y = Enum.sum(ys) / n

    {cross, square_x, square_y} =
      Enum.zip(xs, ys)
      |> Enum.reduce({0.0, 0.0, 0.0}, fn {x, y}, {xy, xx, yy} ->
        dx = x - mean_x
        dy = y - mean_y
        {xy + dx * dy, xx + dx * dx, yy + dy * dy}
      end)

    denominator = :math.sqrt(square_x * square_y)
    if denominator > 0, do: cross / denominator
  end

  defp pearson(_xs, _ys), do: nil

  defp spearman(xs, ys) do
    pearson(ranks(xs), ranks(ys))
  end

  defp ranks(values) do
    indexed = Enum.with_index(values)

    indexed
    |> Enum.sort_by(fn {value, _index} -> value end)
    |> Enum.chunk_by(fn {value, _index} -> value end)
    |> Enum.reduce({%{}, 1}, fn group, {ranked, next_rank} ->
      size = length(group)
      average_rank = (next_rank + next_rank + size - 1) / 2

      ranked =
        Enum.reduce(group, ranked, fn {_value, original_index}, acc ->
          Map.put(acc, original_index, average_rank)
        end)

      {ranked, next_rank + size}
    end)
    |> elem(0)
    |> then(fn ranked -> for index <- 0..(length(values) - 1), do: Map.fetch!(ranked, index) end)
  end

  defp half_correlations(pairs) do
    half = div(length(pairs), 2)
    {first, second} = Enum.split(pairs, half)
    {pair_spearman(first), pair_spearman(second)}
  end

  defp pair_spearman(pairs) when length(pairs) >= 3 do
    spearman(Enum.map(pairs, & &1.factor), Enum.map(pairs, & &1.outcome))
  end

  defp pair_spearman(_pairs), do: nil

  # A lightweight nuisance adjustment suited to a one-year personal series:
  # sequentially remove weekday, season, and (when present) travel-group means
  # from both variables, then recompute rank correlation on the residuals.
  defp adjusted_spearman(pairs, factor_id) do
    adjusted =
      pairs
      |> demean(&Date.day_of_week(&1.date))
      |> demean(&season(&1.date))
      |> maybe_demean_travel(factor_id)

    pair_spearman(adjusted)
  end

  defp demean(pairs, group_fun) do
    means =
      pairs
      |> Enum.group_by(group_fun)
      |> Map.new(fn {group, rows} ->
        {group, {mean(Enum.map(rows, & &1.factor)), mean(Enum.map(rows, & &1.outcome))}}
      end)

    Enum.map(pairs, fn row ->
      {factor_mean, outcome_mean} = Map.fetch!(means, group_fun.(row))
      %{row | factor: row.factor - factor_mean, outcome: row.outcome - outcome_mean}
    end)
  end

  defp maybe_demean_travel(pairs, "location.travel_day"), do: pairs

  defp maybe_demean_travel(pairs, _factor_id) do
    if Enum.any?(pairs, &is_number(&1.travel)),
      do: demean(pairs, &(&1.travel || 0)),
      else: pairs
  end

  defp attach_q_values([]), do: []

  defp attach_q_values(results) do
    count = length(results)

    q_by_key =
      results
      |> Enum.sort_by(& &1.p_value)
      |> Enum.with_index(1)
      |> Enum.reverse()
      |> Enum.reduce({%{}, 1.0}, fn {result, rank}, {acc, prior_q} ->
        q = min(prior_q, min(1.0, result.p_value * count / rank))
        {Map.put(acc, hypothesis_key(result), q), q}
      end)
      |> elem(0)

    Enum.map(results, fn result ->
      result
      |> Map.put(:q_value, Map.fetch!(q_by_key, hypothesis_key(result)))
      |> Map.put(:fingerprint_seed, :erlang.phash2(hypothesis_key(result)))
    end)
  end

  defp fisher_p_value(nil, _n), do: 1.0
  defp fisher_p_value(_r, n) when n < 4, do: 1.0
  defp fisher_p_value(r, _n) when abs(r) >= 1.0, do: 0.0

  defp fisher_p_value(r, n) do
    z = abs(:math.atanh(r)) * :math.sqrt(n - 3)
    :math.erfc(z / :math.sqrt(2))
  end

  defp block_bootstrap_ci(pairs, seed) do
    blocks = Enum.chunk_every(pairs, @block_size)
    state = :rand.seed_s(:exsss, seed_tuple(seed))

    {values, _state} =
      Enum.map_reduce(1..@bootstrap_samples, state, fn _sample, rand_state ->
        {sample, rand_state} = resample_blocks(blocks, length(pairs), rand_state)
        {pair_spearman(sample), rand_state}
      end)

    values = values |> Enum.filter(&is_number/1) |> Enum.sort()

    case values do
      [] -> [0.0, 0.0]
      _ -> [percentile(values, 0.025), percentile(values, 0.975)]
    end
  end

  defp resample_blocks(blocks, target_length, state) do
    {chosen, state} =
      Enum.map_reduce(1..length(blocks), state, fn _index, rand_state ->
        {pick, rand_state} = :rand.uniform_s(length(blocks), rand_state)
        {Enum.at(blocks, pick - 1), rand_state}
      end)

    {chosen |> List.flatten() |> Enum.take(target_length), state}
  end

  defp percentile(values, fraction) do
    index = round((length(values) - 1) * fraction)
    Enum.at(values, index)
  end

  defp evidence_state(result, [low, high]) do
    bounded? = (low > 0 and high > 0) or (low < 0 and high < 0)
    adjusted? = same_direction?(result.adjusted_r, result.spearman)

    cond do
      bounded? and adjusted? and result.n >= 60 and result.q_value <= 0.05 -> "robust"
      bounded? and adjusted? -> "recurring"
      true -> "tentative"
    end
  end

  defp meaningful?(value), do: is_number(value) and abs(value) >= @min_abs_r

  defp stable_half?(half, overall) do
    is_number(half) and abs(half) >= @min_half_abs_r and same_direction?(half, overall)
  end

  defp same_direction?(left, right) when is_number(left) and is_number(right) do
    (left > 0 and right > 0) or (left < 0 and right < 0)
  end

  defp same_direction?(_left, _right), do: false

  # ── aggregate result helpers ────────────────────────────────────────────────

  defp group_stats(_pairs, kind) when kind != "binary", do: nil

  defp group_stats(pairs, "binary") do
    {on, off} = Enum.split_with(pairs, &(&1.factor > 0))

    %{
      "on" => stats(Enum.map(on, & &1.outcome)),
      "off" => stats(Enum.map(off, & &1.outcome))
    }
  end

  defp stats(values), do: %{"n" => length(values), "mean" => round4(mean(values))}

  defp sources(pairs, field) do
    pairs
    |> Enum.map(&Map.get(&1, field))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp summary(factor, outcome, lag, direction) do
    timing =
      case lag do
        0 -> "on the same day"
        1 -> "one day later"
        days -> "#{days} days later"
      end

    "#{factor.label} was associated with a #{direction} change in #{outcome.label} #{timing}."
  end

  defp fingerprint(factor, outcome, lag, factor_sources, outcome_sources) do
    identity = [@algorithm_version, factor, outcome, lag, factor_sources, outcome_sources]

    :crypto.hash(:sha256, Jason.encode!(identity))
    |> Base.encode16(case: :lower)
  end

  defp hypothesis_key(result), do: {result.factor.id, result.outcome.id, result.lag}
  defp first_date([first | _]), do: Date.to_iso8601(first.date)
  defp last_date(pairs), do: pairs |> List.last() |> Map.fetch!(:date) |> Date.to_iso8601()

  defp evidence_rank("robust"), do: 3
  defp evidence_rank("recurring"), do: 2
  defp evidence_rank("tentative"), do: 1
  defp evidence_rank(_state), do: 0

  defp season(%Date{month: month}) when month in [12, 1, 2], do: :winter
  defp season(%Date{month: month}) when month in [3, 4, 5], do: :spring
  defp season(%Date{month: month}) when month in [6, 7, 8], do: :summer
  defp season(%Date{}), do: :autumn

  defp seed_tuple(seed) do
    a = max(seed, 1)

    {a, rem(a * 1_103_515_245 + 12_345, 2_147_483_647) + 1,
     rem(a * 48_271 + 1, 2_147_483_647) + 1}
  end

  defp date(%Date{} = date), do: date

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, parsed} -> parsed
      _ -> nil
    end
  end

  defp date(_value), do: nil

  defp domain(id), do: id |> String.split(".", parts: 2) |> List.first()

  defp humanize(id) do
    id
    |> String.replace(".", ": ")
    |> String.replace("_", " ")
  end

  defp mean([]), do: nil
  defp mean(values), do: Enum.sum(values) / length(values)

  defp round4(nil), do: nil
  defp round4(value), do: Float.round(value * 1.0, 4)
  defp round6(value), do: Float.round(value * 1.0, 6)

  defp drop_nil(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp existing_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  defp value(map, key, default) when is_map(map) do
    Map.get(map, key, Map.get(map, String.to_existing_atom(key), default))
  rescue
    ArgumentError -> Map.get(map, key, default)
  end

  defp value(_map, _key, default), do: default
end
