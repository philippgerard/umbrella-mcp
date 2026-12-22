defmodule Mcp.Insights.DiscoveryV2 do
  @moduledoc """
  Conservative, deterministic v2 pattern discovery over the existing daily
  feature-matrix contract.

  The scanner separates an oldest-days training segment from a newest-days
  temporal holdout, adjusts ranked series for calendar structure and serial
  persistence, and uses circular-shift max-statistic inference. Its result is a
  privacy-safe aggregate contract: candidates, readiness, rejection counts, and
  bounded per-hypothesis lifecycle evaluations. Daily provenance is preserved
  exactly only when it is a 1..128-byte code-safe identifier; invalid provenance
  is dropped before coverage or evidence is assembled. It performs no persistence.
  """

  alias Mcp.Insights.{NullInference, Readiness, Statistics}

  @algorithm_version "patterns-v2"
  @evidence_model_version 2
  @default_holdout_days 91
  @default_training_shifts 127
  @default_holdout_shifts 63
  @default_min_training_null_shifts 40
  @default_min_holdout_null_shifts 20
  @default_training_effect 0.2
  @default_holdout_effect 0.15
  @default_alpha 0.05
  @provenance_pattern ~r/\A[A-Za-z0-9_.:-]+\z/

  @eligibility_reasons ~w(
    eligible insufficient_full_pairs insufficient_coverage insufficient_training_pairs
    insufficient_holdout_pairs insufficient_month_spread insufficient_half_balance
    factor_source_missing outcome_source_missing factor_source_changed outcome_source_changed
    binary_group_imbalance factor_low_cardinality outcome_low_cardinality invalid_pairs
  )
  @training_reasons ~w(
    nuisance_fit_failed zero_variance insufficient_pairs invalid_rows null_unavailable
    unsafe_observation effect_too_small direction_disagreement familywise_rejected training_passed
  )
  @holdout_reasons ~w(
    nuisance_fit_failed zero_variance insufficient_pairs invalid_rows holdout_null_unavailable
    unsafe_observation holdout_wrong_direction holdout_effect_too_small
    holdout_familywise_rejected holdout_passed
  )

  @doc """
  Scan a matrix and return aggregate v2 evidence.

  Options tune deterministic thresholds for focused tests and may include
  `:prior_evidence`, a map keyed by semantic fingerprint. Prior entries may use
  atom or string keys for `direction`, `n`, `coverage`, `factor_sources`, and
  `outcome_sources`. Without comparable prior evidence, non-hits are neutral.
  """
  @spec scan(map(), keyword()) :: map()
  def scan(matrix, opts \\ [])

  def scan(matrix, opts) when is_map(matrix) and is_list(opts) do
    definitions = normalize_definitions(value(matrix, "definitions", []))
    days = normalize_days(value(matrix, "days", []))
    context = context(days, matrix, opts)
    feature_coverage = Readiness.feature_coverage(days, definitions)

    hypotheses =
      definitions
      |> declared_hypotheses()
      |> Enum.map(&prepare_hypothesis(&1, days, context, opts))

    training_null =
      hypotheses
      |> Enum.filter(&stats_ready?/1)
      |> Enum.map(&null_hypothesis(&1, :training))
      |> NullInference.max_t(
        shifts: Keyword.get(opts, :training_shifts, @default_training_shifts)
      )

    hypotheses =
      Enum.map(hypotheses, &classify_training(&1, training_null, opts))

    holdout_null =
      hypotheses
      |> Enum.filter(&(&1.training_reason == :training_passed and is_map(&1.holdout_stats)))
      |> Enum.map(&null_hypothesis(&1, :holdout))
      |> NullInference.max_t(
        shifts: Keyword.get(opts, :holdout_shifts, @default_holdout_shifts),
        mode: :signed
      )

    hypotheses = Enum.map(hypotheses, &classify_holdout(&1, holdout_null, opts))

    candidates =
      hypotheses
      |> Enum.filter(&(&1.training_reason == :training_passed))
      |> Enum.map(&candidate(&1, context))

    eligible_count = Enum.count(hypotheses, &is_nil(&1.eligibility_reason))
    warnings = warnings(matrix, hypotheses)

    %{
      "algorithm_version" => @algorithm_version,
      "evidence_model_version" => @evidence_model_version,
      "candidates" => candidates,
      "evaluations" => Enum.map(hypotheses, &evaluation(&1, opts)),
      "readiness" => %{
        "status" => readiness_status(eligible_count, warnings),
        "thresholds" => Readiness.threshold_snapshot(opts),
        "day_count" => context.day_count,
        "training_days" => context.training_days,
        "holdout_days" => context.holdout_days,
        "declared_hypotheses" => length(hypotheses),
        "eligible_hypotheses" => eligible_count,
        "training_null_shifts" => training_null.shifts,
        "holdout_null_shifts" => holdout_null.shifts,
        "window_from" => context.from,
        "window_to" => context.to
      },
      "feature_coverage" => feature_coverage,
      "rejection_funnel" => %{
        "eligibility" =>
          funnel(hypotheses, &(&1.eligibility_reason || :eligible), @eligibility_reasons),
        "training" =>
          hypotheses
          |> Enum.filter(&is_nil(&1.eligibility_reason))
          |> funnel(& &1.training_reason, @training_reasons),
        "holdout" =>
          hypotheses
          |> Enum.filter(&(&1.training_reason == :training_passed))
          |> funnel(& &1.holdout_reason, @holdout_reasons)
      },
      "warnings" => warnings
    }
  end

  def scan(_matrix, _opts), do: empty_result()

  defp prepare_hypothesis(hypothesis, days, context, opts) do
    pairs = pair(days, hypothesis.factor.id, hypothesis.outcome.id, hypothesis.lag)

    base =
      Map.merge(hypothesis, %{
        key: semantic_fingerprint(hypothesis),
        semantic_fingerprint: semantic_fingerprint(hypothesis),
        pairs: pairs,
        eligibility_reason: nil,
        metrics: empty_metrics(pairs, context),
        full_stats: nil,
        training_stats: nil,
        holdout_stats: nil,
        stats_reason: nil,
        training_reason: nil,
        holdout_reason: nil,
        training_p: nil,
        holdout_p: nil
      })

    readiness_context = %{
      day_count: context.day_count,
      training_to: context.training_to,
      midpoint: context.midpoint,
      factor_kind: hypothesis.factor.kind
    }

    case Readiness.hypothesis(pairs, readiness_context, opts) do
      {:error, reason, metrics} ->
        %{
          base
          | eligibility_reason: reason,
            metrics: metrics,
            training_reason: :not_evaluable,
            holdout_reason: :not_evaluable
        }

      {:ok, metrics} ->
        training_pairs = Enum.filter(pairs, &(Date.compare(&1.date, context.training_to) != :gt))
        holdout_pairs = Enum.filter(pairs, &(Date.compare(&1.date, context.training_to) == :gt))
        stat_opts = [factor_kind: hypothesis.factor.kind, factor_id: hypothesis.factor.id]

        with {:ok, full_stats} <- Statistics.evaluate(pairs, stat_opts),
             {:ok, training_stats} <- Statistics.evaluate(training_pairs, stat_opts),
             {:ok, holdout_stats} <- Statistics.evaluate(holdout_pairs, stat_opts) do
          %{
            base
            | metrics: metrics,
              full_stats: full_stats,
              training_stats: training_stats,
              holdout_stats: holdout_stats
          }
        else
          {:error, reason} ->
            %{
              base
              | metrics: metrics,
                stats_reason: reason,
                training_reason: normalize_training_reason(reason),
                holdout_reason: normalize_holdout_reason(reason)
            }
        end
    end
  end

  defp stats_ready?(hypothesis) do
    is_nil(hypothesis.eligibility_reason) and is_map(hypothesis.training_stats)
  end

  defp classify_training(%{eligibility_reason: reason} = hypothesis, _null, _opts)
       when not is_nil(reason),
       do: hypothesis

  defp classify_training(%{stats_reason: reason} = hypothesis, _null, _opts)
       when not is_nil(reason),
       do: hypothesis

  defp classify_training(hypothesis, null, opts) do
    p = Map.get(null.p_values, hypothesis.key)
    effect = hypothesis.training_stats.adjusted_r
    raw = hypothesis.training_stats.raw_spearman_r
    minimum_effect = Keyword.get(opts, :training_effect, @default_training_effect)
    alpha = Keyword.get(opts, :alpha, @default_alpha)

    minimum_shifts =
      Keyword.get(opts, :min_training_null_shifts, @default_min_training_null_shifts)

    reason =
      cond do
        null.shifts < minimum_shifts or not is_number(p) -> :null_unavailable
        abs(effect) < minimum_effect -> :effect_too_small
        not same_direction?(raw, effect) -> :direction_disagreement
        p > alpha -> :familywise_rejected
        true -> :training_passed
      end

    %{hypothesis | training_reason: reason, training_p: p}
  end

  defp classify_holdout(%{training_reason: reason} = hypothesis, _null, _opts)
       when reason != :training_passed,
       do: hypothesis

  defp classify_holdout(hypothesis, null, opts) do
    p = Map.get(null.p_values, hypothesis.key)
    effect = hypothesis.holdout_stats.adjusted_r
    expected = direction(hypothesis.training_stats.adjusted_r)
    minimum_effect = Keyword.get(opts, :holdout_effect, @default_holdout_effect)
    alpha = Keyword.get(opts, :alpha, @default_alpha)
    minimum_shifts = Keyword.get(opts, :min_holdout_null_shifts, @default_min_holdout_null_shifts)

    reason =
      cond do
        null.shifts < minimum_shifts or not is_number(p) -> :holdout_null_unavailable
        direction(effect) != expected -> :holdout_wrong_direction
        abs(effect) < minimum_effect -> :holdout_effect_too_small
        p > alpha -> :holdout_familywise_rejected
        true -> :holdout_passed
      end

    %{hypothesis | holdout_reason: reason, holdout_p: p}
  end

  defp null_hypothesis(hypothesis, :training) do
    %{
      key: hypothesis.key,
      xs: hypothesis.training_stats.xs,
      ys: hypothesis.training_stats.ys,
      observed: hypothesis.training_stats.adjusted_r
    }
  end

  defp null_hypothesis(hypothesis, :holdout) do
    %{
      key: hypothesis.key,
      xs: hypothesis.holdout_stats.xs,
      ys: hypothesis.holdout_stats.ys,
      observed: hypothesis.holdout_stats.adjusted_r,
      sign: if(direction(hypothesis.training_stats.adjusted_r) == "positive", do: 1.0, else: -1.0)
    }
  end

  defp candidate(hypothesis, context) do
    stats = hypothesis.training_stats
    metrics = hypothesis.metrics
    direction = direction(hypothesis.training_stats.adjusted_r)

    evidence_state =
      if hypothesis.holdout_reason == :holdout_passed, do: "recurring", else: "tentative"

    fingerprint = evidence_fingerprint(hypothesis, metrics)

    %{
      "algorithm_version" => @algorithm_version,
      "evidence_model_version" => @evidence_model_version,
      "fingerprint" => fingerprint,
      "semantic_fingerprint" => hypothesis.semantic_fingerprint,
      "factor" => hypothesis.factor.id,
      "factor_domain" => hypothesis.factor.domain,
      "factor_label" => hypothesis.factor.label,
      "outcome" => hypothesis.outcome.id,
      "outcome_domain" => hypothesis.outcome.domain,
      "outcome_label" => hypothesis.outcome.label,
      "lag_days" => hypothesis.lag,
      "direction" => direction,
      "evidence_state" => evidence_state,
      "n" => metrics.n,
      "pearson_r" => round4(stats.raw_pearson_r),
      "spearman_r" => round4(stats.raw_spearman_r),
      "adjusted_level_spearman_r" => round4(stats.adjusted_level_r),
      "adjusted_spearman_r" => round4(stats.adjusted_r),
      "familywise_p" => round6(hypothesis.training_p),
      "from" => context.from,
      "to" => context.to,
      "coverage" => round4(metrics.coverage),
      "factor_sources" => metrics.factor_sources,
      "outcome_sources" => metrics.outcome_sources,
      "summary" => summary(hypothesis, direction),
      "groups" => group_stats(hypothesis.pairs, hypothesis.factor.kind),
      "training" =>
        segment_evidence(
          hypothesis.training_stats,
          hypothesis.training_p,
          hypothesis.training_reason
        ),
      "holdout" =>
        segment_evidence(
          hypothesis.holdout_stats,
          hypothesis.holdout_p,
          hypothesis.holdout_reason
        ),
      "readiness" => stringify_metrics(metrics),
      "rejection_stage" => to_string(hypothesis.holdout_reason),
      "replication_input" => %{
        "semantic_fingerprint" => hypothesis.semantic_fingerprint,
        "expected_direction" => direction,
        "baseline_through" => context.to,
        "next_epoch_days" => 91,
        "minimum_epoch_pairs" => 24,
        "factor_sources" => metrics.factor_sources,
        "outcome_sources" => metrics.outcome_sources
      }
    }
    |> drop_nil()
  end

  defp evaluation(hypothesis, opts) do
    prior = opts |> Keyword.get(:prior_evidence, %{}) |> prior(hypothesis.semantic_fingerprint)

    comparable =
      prior && lifecycle_evaluable?(hypothesis) &&
        Readiness.comparable?(hypothesis.metrics, prior, opts)

    observed_direction = observed_direction(hypothesis)

    {decision, reason} =
      cond do
        hypothesis.training_reason == :training_passed and is_nil(prior) ->
          {"hit", to_string(hypothesis.holdout_reason)}

        hypothesis.training_reason == :training_passed and comparable and
            observed_direction == prior_direction(prior) ->
          {"hit", to_string(hypothesis.holdout_reason)}

        hypothesis.training_reason == :training_passed and comparable ->
          {"contradiction", "opposite_direction"}

        hypothesis.training_reason != :training_passed and comparable ->
          {"comparable_miss", to_string(hypothesis.training_reason)}

        true ->
          {"not_evaluable", evaluation_reason(hypothesis, prior, comparable)}
      end

    %{
      "fingerprint" => evidence_fingerprint(hypothesis, hypothesis.metrics),
      "semantic_fingerprint" => hypothesis.semantic_fingerprint,
      "factor" => hypothesis.factor.id,
      "outcome" => hypothesis.outcome.id,
      "lag_days" => hypothesis.lag,
      "decision" => decision,
      "reason" => reason,
      "direction" => observed_direction,
      "n" => hypothesis.metrics.n,
      "coverage" => round4(hypothesis.metrics.coverage),
      "readiness" => stringify_metrics(hypothesis.metrics),
      "factor_sources" => hypothesis.metrics.factor_sources,
      "outcome_sources" => hypothesis.metrics.outcome_sources
    }
  end

  defp prior(prior_evidence, key) when is_map(prior_evidence), do: Map.get(prior_evidence, key)
  defp prior(_prior_evidence, _key), do: nil

  defp prior_direction(prior), do: Map.get(prior, :direction, Map.get(prior, "direction"))

  defp evaluation_reason(hypothesis, nil, _comparable),
    do:
      to_string(hypothesis.eligibility_reason || hypothesis.training_reason || :no_prior_evidence)

  defp evaluation_reason(%{eligibility_reason: reason}, _prior, false)
       when not is_nil(reason),
       do: to_string(reason)

  defp evaluation_reason(%{stats_reason: reason}, _prior, false)
       when not is_nil(reason),
       do: to_string(reason)

  defp evaluation_reason(hypothesis, prior, false) do
    prior_factor_sources = prior_list(prior, "factor_sources")
    prior_outcome_sources = prior_list(prior, "outcome_sources")

    cond do
      length(prior_factor_sources) == 1 and
          hypothesis.metrics.factor_sources != prior_factor_sources ->
        "factor_source_changed"

      length(prior_outcome_sources) == 1 and
          hypothesis.metrics.outcome_sources != prior_outcome_sources ->
        "outcome_source_changed"

      true ->
        "non_comparable_coverage_or_sources"
    end
  end

  defp evaluation_reason(hypothesis, _prior, true), do: to_string(hypothesis.training_reason)

  defp prior_list(prior, key),
    do:
      prior
      |> Map.get(key, Map.get(prior, String.to_existing_atom(key), []))
      |> Readiness.sanitize_sources()

  defp lifecycle_evaluable?(hypothesis) do
    is_nil(hypothesis.eligibility_reason) and is_nil(hypothesis.stats_reason) and
      hypothesis.training_reason in [
        :effect_too_small,
        :direction_disagreement,
        :familywise_rejected,
        :training_passed
      ]
  end

  defp observed_direction(%{training_stats: %{adjusted_r: value}}), do: direction(value)
  defp observed_direction(%{full_stats: %{adjusted_r: value}}), do: direction(value)
  defp observed_direction(_hypothesis), do: nil

  defp segment_evidence(nil, _p, reason), do: %{"status" => to_string(reason)}

  defp segment_evidence(stats, p, reason) do
    %{
      "status" => to_string(reason),
      "raw_spearman_r" => round4(stats.raw_spearman_r),
      "adjusted_level_spearman_r" => round4(stats.adjusted_level_r),
      "adjusted_spearman_r" => round4(stats.adjusted_r),
      "familywise_p" => round6(p),
      "factor_ar1" => round4(stats.factor_ar1),
      "outcome_ar1" => round4(stats.outcome_ar1),
      "travel_adjusted" => stats.travel_adjusted,
      "travel_coverage" => round4(stats.travel_coverage)
    }
    |> drop_nil()
  end

  defp pair(days, factor_id, outcome_id, lag) do
    day_map = Map.new(days, &{&1.date, &1})

    days
    |> Enum.flat_map(fn day ->
      outcome_day = Map.get(day_map, Date.add(day.date, lag))
      factor_entry = Map.get(day.values, factor_id)
      outcome_entry = outcome_day && Map.get(outcome_day.values, outcome_id)

      if factor_entry && outcome_entry && is_number(factor_entry.value) &&
           is_number(outcome_entry.value) do
        travel = day.values |> Map.get("location.travel_day") |> entry_value()

        [
          %{
            date: day.date,
            factor: factor_entry.value,
            outcome: outcome_entry.value,
            travel: travel,
            factor_source: factor_entry.source,
            outcome_source: outcome_entry.source
          }
        ]
      else
        []
      end
    end)
  end

  defp entry_value(%{value: value}) when is_number(value), do: value
  defp entry_value(_entry), do: nil

  defp context([], matrix, _opts) do
    %{
      day_count: 0,
      training_days: 0,
      holdout_days: 0,
      training_to: ~D[1970-01-01],
      midpoint: ~D[1970-01-01],
      from: value(matrix, "from", nil),
      to: value(matrix, "to", nil)
    }
  end

  defp context(days, matrix, opts) do
    day_count = length(days)
    requested_holdout = Keyword.get(opts, :holdout_days, @default_holdout_days)
    holdout_days = min(max(requested_holdout, 1), max(day_count - 1, 1))
    training_days = max(day_count - holdout_days, 0)
    first = List.first(days).date
    last = List.last(days).date

    training_to =
      if training_days > 0, do: Enum.at(days, training_days - 1).date, else: Date.add(first, -1)

    midpoint = Enum.at(days, div(day_count - 1, 2)).date

    %{
      day_count: day_count,
      training_days: training_days,
      holdout_days: day_count - training_days,
      training_to: training_to,
      midpoint: midpoint,
      from: value(matrix, "from", Date.to_iso8601(first)),
      to: value(matrix, "to", Date.to_iso8601(last))
    }
  end

  defp declared_hypotheses(definitions) do
    for factor <- definitions,
        "factor" in factor.roles,
        outcome <- definitions,
        "outcome" in outcome.roles,
        factor.id != outcome.id,
        lag <- allowed_lags(factor, outcome) do
      %{factor: factor, outcome: outcome, lag: lag}
    end
  end

  defp allowed_lags(factor, outcome) do
    lags = Enum.filter(factor.allowed_lags, &(is_integer(&1) and &1 >= 0 and &1 <= 7))

    case {factor.alignment, outcome.alignment} do
      {"calendar_day", "wake_day"} -> Enum.filter(lags, &(&1 >= 1))
      _other -> lags
    end
  end

  defp normalize_definitions(definitions) when is_map(definitions) do
    Enum.map(definitions, fn {id, definition} ->
      normalize_definition(definition, to_string(id))
    end)
  end

  defp normalize_definitions(definitions) when is_list(definitions) do
    Enum.map(definitions, &normalize_definition(&1, nil))
  end

  defp normalize_definitions(_definitions), do: []

  defp normalize_definition(definition, fallback) do
    id = to_string(value(definition, "id", fallback || ""))
    role = value(definition, "role", nil)

    %{
      id: id,
      domain: to_string(value(definition, "domain", domain(id))),
      label: to_string(value(definition, "label", humanize(id))),
      kind: to_string(value(definition, "kind", "continuous")),
      roles:
        value(definition, "roles", if(role, do: [role], else: []))
        |> List.wrap()
        |> Enum.map(&to_string/1),
      alignment: to_string(value(definition, "alignment", "calendar_day")),
      allowed_lags: value(definition, "allowed_lags", [0, 1]) |> List.wrap()
    }
  end

  defp normalize_days(days) when is_list(days) do
    days
    |> Enum.flat_map(fn day ->
      case parse_date(value(day, "date", nil)) do
        nil -> []
        date -> [%{date: date, values: normalize_values(value(day, "features", day))}]
      end
    end)
    |> Enum.sort_by(& &1.date, Date)
  end

  defp normalize_days(_days), do: []

  defp normalize_values(values) when is_map(values) do
    values
    |> Enum.reduce(%{}, fn {id, raw}, acc ->
      case normalize_entry(raw) do
        nil -> acc
        entry -> Map.put(acc, to_string(id), entry)
      end
    end)
    |> Map.drop(["date", "features"])
  end

  defp normalize_values(_values), do: %{}

  defp normalize_entry(value) when is_number(value), do: %{value: value, source: nil}

  defp normalize_entry(value) when is_map(value) do
    case value(value, "value", nil) do
      number when is_number(number) ->
        %{value: number, source: normalize_provenance(value(value, "source", nil))}

      _other ->
        nil
    end
  end

  defp normalize_entry(_value), do: nil

  defp warnings(matrix, hypotheses) do
    []
    |> maybe_warning(value(matrix, "sources_skipped", []) != [], "sources_skipped")
    |> maybe_warning(value(matrix, "truncated", []) != [], "truncated_sources")
    |> maybe_warning(
      Enum.any?(hypotheses, fn hypothesis ->
        hypothesis.factor.id != "location.travel_day" and is_map(hypothesis.full_stats) and
          not hypothesis.full_stats.travel_adjusted and
          hypothesis.full_stats.travel_coverage > 0
      end),
      "travel_adjustment_unavailable"
    )
    |> Enum.reverse()
  end

  defp maybe_warning(warnings, true, warning), do: [warning | warnings]
  defp maybe_warning(warnings, false, _warning), do: warnings

  defp readiness_status(0, _warnings), do: "not_ready"
  defp readiness_status(_count, []), do: "ready"
  defp readiness_status(_count, _warnings), do: "limited"

  defp funnel(rows, fun, reasons) do
    counts = Enum.frequencies_by(rows, fun)

    Map.new(reasons, fn reason ->
      {reason, Map.get(counts, String.to_existing_atom(reason), 0)}
    end)
  end

  defp empty_metrics(pairs, context) do
    %{
      n: length(pairs),
      coverage: if(context.day_count > 0, do: length(pairs) / context.day_count, else: 0.0),
      training_n: 0,
      holdout_n: 0,
      covered_months: 0,
      first_half_n: 0,
      second_half_n: 0,
      factor_source_observed_n: Enum.count(pairs, &Readiness.valid_source?(&1.factor_source)),
      outcome_source_observed_n: Enum.count(pairs, &Readiness.valid_source?(&1.outcome_source)),
      factor_sources:
        pairs
        |> Enum.map(& &1.factor_source)
        |> Readiness.sanitize_sources(),
      outcome_sources:
        pairs
        |> Enum.map(& &1.outcome_source)
        |> Readiness.sanitize_sources()
    }
  end

  defp evidence_fingerprint(hypothesis, metrics) do
    [
      @evidence_model_version,
      hypothesis.factor.id,
      hypothesis.outcome.id,
      hypothesis.lag,
      metrics.factor_sources,
      metrics.outcome_sources
    ]
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp semantic_fingerprint(hypothesis) do
    [@evidence_model_version, hypothesis.factor.id, hypothesis.outcome.id, hypothesis.lag]
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp summary(hypothesis, direction) do
    timing =
      if(hypothesis.lag == 0,
        do: "on the same day",
        else: "#{hypothesis.lag} day#{if(hypothesis.lag == 1, do: "", else: "s")} later"
      )

    "#{hypothesis.factor.label} was associated with a #{direction} change in #{hypothesis.outcome.label} #{timing}."
  end

  defp group_stats(_pairs, kind) when kind != "binary", do: nil

  defp group_stats(pairs, "binary") do
    {on, off} = Enum.split_with(pairs, &(&1.factor > 0))
    %{"on" => stats(on), "off" => stats(off)}
  end

  defp stats(rows) do
    values = Enum.map(rows, & &1.outcome)

    %{
      "n" => length(values),
      "mean" => if(values == [], do: nil, else: round4(Enum.sum(values) / length(values)))
    }
  end

  defp normalize_training_reason(reason)
       when reason in [:zero_variance, :insufficient_pairs, :invalid_rows, :unsafe_observation],
       do: reason

  defp normalize_training_reason(_reason), do: :nuisance_fit_failed

  defp normalize_holdout_reason(reason)
       when reason in [:zero_variance, :insufficient_pairs, :invalid_rows, :unsafe_observation],
       do: reason

  defp normalize_holdout_reason(_reason), do: :nuisance_fit_failed

  defp direction(value) when is_number(value) and value > 0, do: "positive"
  defp direction(value) when is_number(value) and value < 0, do: "negative"
  defp direction(_value), do: nil

  defp same_direction?(left, right),
    do: direction(left) != nil and direction(left) == direction(right)

  defp stringify_metrics(metrics),
    do: Map.new(metrics, fn {key, value} -> {to_string(key), value} end)

  defp domain(id), do: id |> String.split(".", parts: 2) |> List.first()
  defp humanize(id), do: id |> String.replace(".", ": ") |> String.replace("_", " ")

  defp normalize_provenance(source) when is_binary(source) do
    if Readiness.valid_source?(source) and Regex.match?(@provenance_pattern, source),
      do: source,
      else: nil
  end

  defp normalize_provenance(_source), do: nil
  defp parse_date(%Date{} = date), do: date

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      _error -> nil
    end
  end

  defp parse_date(_value), do: nil

  defp value(map, key, default) when is_map(map) do
    Map.get(map, key, atom_value(map, key, default))
  end

  defp value(_map, _key, default), do: default

  defp atom_value(map, key, default) do
    Map.get(map, String.to_existing_atom(key), default)
  rescue
    ArgumentError -> default
  end

  defp round4(nil), do: nil
  defp round4(value), do: Float.round(value * 1.0, 4)
  defp round6(nil), do: nil
  defp round6(value), do: Float.round(value * 1.0, 6)
  defp drop_nil(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()

  defp empty_result do
    %{
      "algorithm_version" => @algorithm_version,
      "evidence_model_version" => @evidence_model_version,
      "candidates" => [],
      "evaluations" => [],
      "readiness" => %{
        "status" => "not_ready",
        "day_count" => 0,
        "declared_hypotheses" => 0,
        "eligible_hypotheses" => 0
      },
      "feature_coverage" => %{},
      "rejection_funnel" => %{"eligibility" => %{}, "training" => %{}, "holdout" => %{}},
      "warnings" => []
    }
  end
end
