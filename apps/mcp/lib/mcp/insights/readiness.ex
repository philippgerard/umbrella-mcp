defmodule Mcp.Insights.Readiness do
  @moduledoc """
  Aggregate feature coverage and pair-level readiness gates for pattern v2.

  Outputs contain dates, counts, ratios, and bounded code-declared source
  identifiers; they never contain daily measurements or owner-entered content.
  """

  @defaults %{
    min_pairs: 92,
    min_coverage: 0.25,
    min_training_pairs: 60,
    min_holdout_pairs: 24,
    min_covered_months: 9,
    min_pairs_per_month: 5,
    min_half_pairs: 30,
    min_unique: 8,
    max_dominant_fraction: 0.9,
    binary_min_each: 20,
    binary_training_min_each: 14,
    binary_holdout_min_each: 6
  }
  @max_sources 16
  @max_source_bytes 128
  @source_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]*\z/

  @doc "Snapshot the effective, code-declared eligibility thresholds with JSON-safe keys."
  def threshold_snapshot(opts \\ []) do
    opts
    |> thresholds()
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
  end

  @doc "Coverage for every code-declared feature over the supplied daily matrix."
  def feature_coverage(days, definitions) when is_list(days) and is_list(definitions) do
    dates = Enum.map(days, & &1.date)

    Map.new(definitions, fn definition ->
      observed =
        days
        |> Enum.flat_map(fn day ->
          case Map.get(day.values, definition.id) do
            %{value: value} = entry when is_number(value) -> [{day.date, entry.source}]
            _other -> []
          end
        end)

      observed_dates = Enum.map(observed, &elem(&1, 0))

      {definition.id,
       %{
         "observed_days" => length(observed_dates),
         "missing_days" => max(length(days) - length(observed_dates), 0),
         "coverage_ratio" => ratio(length(observed_dates), length(days)),
         "latest_observed_date" => iso_or_nil(List.last(observed_dates)),
         "longest_gap_days" => longest_gap(dates, MapSet.new(observed_dates)),
         "covered_months" => covered_months(observed_dates, 1),
         "months_with_five_days" => covered_months(observed_dates, 5),
         "sources" =>
           observed
           |> Enum.map(&elem(&1, 1))
           |> sanitize_sources()
       }}
    end)
  end

  def feature_coverage(_days, _definitions), do: %{}

  @doc "Apply full-window, temporal-spread, cardinality, and binary-balance gates."
  def hypothesis(pairs, context, opts \\ [])

  def hypothesis(pairs, context, opts) when is_list(pairs) and is_map(context) do
    thresholds = thresholds(opts)
    dates = Enum.map(pairs, & &1.date)
    training = Enum.filter(pairs, &(Date.compare(&1.date, context.training_to) != :gt))
    holdout = Enum.filter(pairs, &(Date.compare(&1.date, context.training_to) == :gt))
    coverage = ratio(length(pairs), context.day_count)
    month_count = covered_months(dates, thresholds.min_pairs_per_month)

    {first_half, second_half} =
      Enum.split_with(pairs, &(Date.compare(&1.date, context.midpoint) != :gt))

    metrics = %{
      n: length(pairs),
      coverage: coverage,
      training_n: length(training),
      holdout_n: length(holdout),
      covered_months: month_count,
      first_half_n: length(first_half),
      second_half_n: length(second_half),
      factor_source_observed_n: source_observed_count(pairs, :factor_source),
      outcome_source_observed_n: source_observed_count(pairs, :outcome_source),
      factor_sources: sources(pairs, :factor_source),
      outcome_sources: sources(pairs, :outcome_source)
    }

    reason =
      cond do
        length(pairs) < thresholds.min_pairs ->
          :insufficient_full_pairs

        coverage < thresholds.min_coverage ->
          :insufficient_coverage

        metrics.factor_source_observed_n != length(pairs) ->
          :factor_source_missing

        metrics.outcome_source_observed_n != length(pairs) ->
          :outcome_source_missing

        length(metrics.factor_sources) != 1 ->
          :factor_source_changed

        length(metrics.outcome_sources) != 1 ->
          :outcome_source_changed

        length(training) < thresholds.min_training_pairs ->
          :insufficient_training_pairs

        length(holdout) < thresholds.min_holdout_pairs ->
          :insufficient_holdout_pairs

        month_count < thresholds.min_covered_months ->
          :insufficient_month_spread

        length(first_half) < thresholds.min_half_pairs or
            length(second_half) < thresholds.min_half_pairs ->
          :insufficient_half_balance

        context.factor_kind == "binary" and
            not binary_balanced?(pairs, training, holdout, thresholds) ->
          :binary_group_imbalance

        context.factor_kind != "binary" and
            low_cardinality?(Enum.map(pairs, & &1.factor), thresholds) ->
          :factor_low_cardinality

        low_cardinality?(Enum.map(pairs, & &1.outcome), thresholds) ->
          :outcome_low_cardinality

        true ->
          nil
      end

    if reason, do: {:error, reason, metrics}, else: {:ok, metrics}
  end

  def hypothesis(_pairs, _context, _opts), do: {:error, :invalid_pairs, %{}}

  @doc "Whether current aggregate evidence is comparable to a prior canonical observation."
  def comparable?(metrics, prior, opts \\ [])

  def comparable?(metrics, prior, opts) when is_map(metrics) and is_map(prior) do
    thresholds = thresholds(opts)
    prior_n = number(prior, :n, 0)
    prior_coverage = number(prior, :coverage, 0.0)
    prior_factor_sources = list(prior, :factor_sources)
    prior_outcome_sources = list(prior, :outcome_sources)
    current_factor_sources = sanitize_sources(metrics.factor_sources)
    current_outcome_sources = sanitize_sources(metrics.outcome_sources)

    current_sources_known? =
      metrics.factor_source_observed_n == metrics.n and
        metrics.outcome_source_observed_n == metrics.n and
        length(current_factor_sources) == 1 and length(current_outcome_sources) == 1

    prior_sources_known? =
      length(prior_factor_sources) == 1 and length(prior_outcome_sources) == 1

    current_sources_known? and prior_sources_known? and
      prior_factor_sources == current_factor_sources and
      prior_outcome_sources == current_outcome_sources and
      metrics.n >= max(thresholds.min_pairs, ceil(prior_n * 0.8)) and
      metrics.coverage >= max(thresholds.min_coverage, prior_coverage - 0.10)
  end

  def comparable?(_metrics, _prior, _opts), do: false

  @doc false
  def sanitize_sources(sources) do
    sources
    |> List.wrap()
    |> Enum.filter(&valid_source?/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_sources)
  end

  @doc false
  def valid_source?(source) when is_binary(source) do
    byte_size(source) in 1..@max_source_bytes and Regex.match?(@source_pattern, source)
  end

  def valid_source?(_source), do: false

  defp thresholds(opts) do
    Enum.reduce(@defaults, %{}, fn {key, default}, acc ->
      Map.put(acc, key, Keyword.get(opts, key, default))
    end)
  end

  defp binary_balanced?(all, training, holdout, thresholds) do
    balanced?(all, thresholds.binary_min_each) and
      balanced?(training, thresholds.binary_training_min_each) and
      balanced?(holdout, thresholds.binary_holdout_min_each)
  end

  defp balanced?(pairs, minimum) do
    {on, off} = Enum.split_with(pairs, &(&1.factor > 0))
    length(on) >= minimum and length(off) >= minimum
  end

  defp low_cardinality?(values, thresholds) do
    frequencies = Enum.frequencies(values)
    unique = map_size(frequencies)
    dominant = frequencies |> Map.values() |> Enum.max(fn -> 0 end)

    unique < thresholds.min_unique or
      ratio(dominant, max(length(values), 1)) > thresholds.max_dominant_fraction
  end

  defp sources(pairs, field) do
    pairs
    |> Enum.map(&Map.get(&1, field))
    |> sanitize_sources()
  end

  defp source_observed_count(pairs, field) do
    Enum.count(pairs, fn pair -> pair |> Map.get(field) |> valid_source?() end)
  end

  defp covered_months(dates, minimum) do
    dates
    |> Enum.frequencies_by(&{&1.year, &1.month})
    |> Enum.count(fn {_month, count} -> count >= minimum end)
  end

  defp longest_gap([], _observed), do: 0

  defp longest_gap(dates, observed) do
    dates
    |> Enum.reduce({0, 0}, fn date, {longest, current} ->
      if MapSet.member?(observed, date),
        do: {longest, 0},
        else: {max(longest, current + 1), current + 1}
    end)
    |> elem(0)
  end

  defp ratio(_value, 0), do: 0.0
  defp ratio(value, total), do: value / total
  defp iso_or_nil(nil), do: nil
  defp iso_or_nil(%Date{} = date), do: Date.to_iso8601(date)

  defp number(map, key, default) do
    Map.get(map, key, Map.get(map, to_string(key), default))
  end

  defp list(map, key) do
    map |> Map.get(key, Map.get(map, to_string(key), [])) |> sanitize_sources()
  end
end
