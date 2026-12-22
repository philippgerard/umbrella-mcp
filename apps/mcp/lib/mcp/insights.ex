defmodule Mcp.Insights do
  @moduledoc """
  DERIVED cross-context correlation reads for questions like "did magnesium
  glycinate help my sleep". Joins per-local-day FACTORS from the food, health,
  and body contexts (caffeine_mg + kcal from food day totals, active_kcal from
  health activities, weight_kg from the unified weight series) with OUTCOMES
  from `biometric_daily` (sleep_minutes, sleep_efficiency, hrv_rmssd_ms,
  rhr_bpm, recovery_score, strain), all through those contexts' PUBLIC reads.
  These direct reads own no source-data copy and are null-tolerant: a day
  missing one factor keeps the others. The context additionally owns
  `insights.db`, which stores only aggregate discovery runs and pattern
  candidates (including evidence history and owner preference), never raw
  source observations.

  `correlate/1` pairs factor(day d) with outcome(day d + lag_days) and computes
  a Pearson r — with its Fisher-z 95% CI and a CI-derived signal label — in
  pure Elixir. The lag matters because factors act across the midnight
  boundary: biometric rows are wake-day dated (the row on day d describes the
  night that ENDED on the morning of d), so caffeine consumed on day d affects
  the night logged under day d+1 — `lag_days: 1` is usually right for sleep
  outcomes.
  `factor: "regimen"` derives a 0/1 per-day presence series from the
  `regimen_items` episode intervals (started_on..ended_on, open-ended while
  ended_on is null; name matched case-insensitively) and adds per-group outcome
  stats (n, mean, sample stddev per group, the mean delta, and Cohen's d).
  Everything here is ASSOCIATION in observational personal data, not causation.

  ## Outcome sources are never mixed

  `biometric_daily` keeps one row per (local_date, source) — whoop, withings and
  manual entries coexist for the same day. Measurement devices are NOT
  interchangeable (mixing them injects device-offset noise into a correlation),
  so an outcome series is ALWAYS single-source: it is never field-merged across
  sources. Per outcome metric, the default is the DOMINANT source — the one with
  the most days carrying a non-nil value for that metric over the window (ties
  broken alphabetically). Each metric picks independently (whoop may win
  sleep_minutes while withings wins rhr_bpm), but any one series stays
  single-source. Passing `source` pins every outcome metric to that one source.

  Granting `insights:read` therefore exposes derived summaries of food, health,
  music, mood, and environment data even when the per-context scopes are not
  granted.
  """

  @factors ~w(caffeine_mg kcal active_kcal weight_kg)
  @outcomes ~w(sleep_minutes sleep_efficiency hrv_rmssd_ms rhr_bpm recovery_score strain)
  @sources ~w(food health music mood environment)

  @max_window_days 366
  @max_lag_days 30

  def factors, do: @factors
  def outcomes, do: @outcomes
  def sources, do: @sources

  defdelegate feature_matrix(from, to, opts \\ []), to: Mcp.Insights.Features, as: :build

  @doc """
  One row per local day in [from, to] (inclusive `%Date{}` bounds, max
  #{@max_window_days} days), joining the available factors + outcomes; nil
  fields are dropped, so a day with no data at all is just `%{"date" => d}`.

  Each day's flat outcome values come from the single chosen source for that
  metric (dominant over the window, or the pinned `source`). A response-level
  `"outcome_sources"` meta maps each reported metric to its per-source day
  counts plus the `"used"` source, and a day carries a `"conflicts"` key ONLY
  when more than one source reported the same metric that day (metric =>
  source => value), surfacing device disagreement without breaking the flat row.

  When any capped health read returns exactly its per-source cap, the response
  carries `"truncated"` (a sorted list of source names — "activity",
  "biometrics"): the window was too dense for the read cap and results may
  under-count. The key is omitted when no source hit its cap.

  `source` (optional) pins every outcome metric to that one source. Returns
  `{:ok, %{"from", "to", "days" => [...], "outcome_sources" => %{}}} | {:error, msg}`.
  """
  def daily_factors(%Date{} = from, %Date{} = to, source \\ nil) do
    cond do
      Date.compare(from, to) == :gt ->
        {:error, "from must be <= to"}

      Date.diff(to, from) + 1 > @max_window_days ->
        {:error, "window too large: max #{@max_window_days} days per call"}

      true ->
        from_iso = Date.to_iso8601(from)
        to_iso = Date.to_iso8601(to)
        {factors, factor_trunc} = factor_metrics_by_day(from_iso, to_iso)
        {bio, bio_trunc} = biometrics_by_source_day(from_iso, to_iso)

        iso_dates = Enum.map(Date.range(from, to), &Date.to_iso8601/1)
        selection = outcome_selection(bio, iso_dates, source)

        days =
          for iso <- iso_dates do
            {flat, conflicts} = flatten_day_outcomes(Map.get(bio, iso, %{}), selection)

            day =
              %{"date" => iso}
              |> Map.merge(Map.get(factors, iso, %{}))
              |> Map.merge(flat)

            if map_size(conflicts) > 0, do: Map.put(day, "conflicts", conflicts), else: day
          end

        {:ok,
         %{
           "from" => from_iso,
           "to" => to_iso,
           "days" => days,
           "outcome_sources" => selection_meta(selection)
         }
         |> put_truncated(factor_trunc ++ bio_trunc)}
    end
  end

  @doc """
  Correlate `factor` on day d with `outcome` on day d+`lag_days` over the
  [from, to] factor window. Params (string keys): `"factor"` (one of
  #{inspect(@factors)} or "regimen" + `"regimen_item"`), `"outcome"` (one of
  #{inspect(@outcomes)}), `"from"`/`"to"` (`%Date{}`), `"lag_days"` (integer,
  default 0, |lag| <= #{@max_lag_days}), `"source"` (optional string, pins the
  outcome series to that one measurement source).

  The outcome series is single-source: by default the dominant source for that
  metric over the outcome window (most days with a non-nil value, ties
  alphabetical), or the pinned `"source"`. The result carries `"outcome_source"`
  (the source used) and `"outcome_sources"` (source => day count with data).

  Returns `{:ok, result}` with n, pearson_r (nil when a series has zero
  variance), `"r_ci95"` (the Fisher-z 95% confidence interval for pearson_r —
  see `fisher_ci95/2`; omitted when unavailable), `"signal"` (the rubric in
  `classify_signal/2`), the paired series, and — for a binary factor —
  per-group outcome stats (n, mean, sample stddev) with the mean delta and
  Cohen's d; `{:ok, %{"error" => "insufficient_data", ...}}` when n < 3;
  `{:ok, %{"error" => "unknown_regimen_item", "given" => item, "tracked" =>
  [...]}}` when a regimen_item matches no tracked episode (tracked lists the
  known item names across both kinds, sorted); `{:error, msg}` on invalid
  params or when a pinned `"source"` reports no `outcome` in the window.

  Results also carry `"truncated"` (see `daily_factors/3`; here the capped
  sources are "activity", "biometrics" and "regimen") when a capped read
  returned exactly its cap. These numbers are ASSOCIATION in observational
  personal data, not causation — confounders (illness, travel, season) are
  not controlled.
  """
  def correlate(
        %{
          "factor" => factor,
          "outcome" => outcome,
          "from" => %Date{} = from,
          "to" => %Date{} = to
        } = p
      ) do
    lag = p["lag_days"] || 0
    source = p["source"]

    with :ok <- validate_factor(factor, p["regimen_item"]),
         :ok <-
           validate(
             outcome in @outcomes,
             "unknown outcome: #{outcome} (one of #{Enum.join(@outcomes, ", ")})"
           ),
         :ok <- validate(Date.compare(from, to) != :gt, "from must be <= to"),
         :ok <-
           validate(
             Date.diff(to, from) + 1 <= @max_window_days,
             "window too large: max #{@max_window_days} days per call"
           ),
         :ok <-
           validate(
             is_integer(lag) and abs(lag) <= @max_lag_days,
             "lag_days must be an integer with |lag_days| <= #{@max_lag_days}"
           ),
         {:ok, factor_fn, regimen_trunc} <- factor_series(factor, p["regimen_item"], from, to) do
      fetch_from = Date.add(from, min(lag, 0))
      fetch_to = Date.add(to, max(lag, 0))

      {factor_by_day, factor_trunc} =
        factor_metrics_by_day(Date.to_iso8601(from), Date.to_iso8601(to))

      {bio, bio_trunc} =
        biometrics_by_source_day(Date.to_iso8601(fetch_from), Date.to_iso8601(fetch_to))

      # Outcome coverage/selection over the lag-shifted outcome days (d + lag).
      outcome_dates =
        Enum.map(Date.range(Date.add(from, lag), Date.add(to, lag)), &Date.to_iso8601/1)

      counts = source_counts(bio, outcome_dates, outcome)

      case resolve_outcome_source(counts, source, outcome) do
        {:error, msg} ->
          {:error, msg}

        {:ok, used} ->
          outcome_by_day = outcome_series_map(bio, outcome_dates, outcome, used)

          series =
            for d <- Date.range(from, to),
                f = factor_fn.(d, factor_by_day),
                o = Map.get(outcome_by_day, Date.to_iso8601(Date.add(d, lag))),
                is_number(f) and is_number(o) do
              %{"date" => Date.to_iso8601(d), "factor" => f, "outcome" => o}
            end

          result =
            build_result(factor, outcome, from, to, lag, p["regimen_item"], series, used, counts)

          {:ok, put_truncated(result, regimen_trunc ++ factor_trunc ++ bio_trunc)}
      end
    else
      {:unknown_regimen_item, tracked} ->
        {:ok,
         %{
           "error" => "unknown_regimen_item",
           "given" => p["regimen_item"],
           "tracked" => tracked
         }}

      {:error, msg} ->
        {:error, msg}
    end
  end

  # ── result assembly ─────────────────────────────────────────────────────────

  defp build_result(factor, outcome, from, to, lag, regimen_item, series, outcome_source, counts) do
    base =
      %{
        "factor" => factor,
        "outcome" => outcome,
        "from" => Date.to_iso8601(from),
        "to" => Date.to_iso8601(to),
        "lag_days" => lag,
        "n" => length(series),
        "outcome_source" => outcome_source,
        "outcome_sources" => counts
      }

    base = if regimen_item, do: Map.put(base, "regimen_item", regimen_item), else: base

    if length(series) < 3 do
      Map.put(base, "error", "insufficient_data")
    else
      xs = Enum.map(series, & &1["factor"])
      ys = Enum.map(series, & &1["outcome"])
      r = pearson(xs, ys)
      ci = fisher_ci95(r, length(series))

      base
      |> Map.put("pearson_r", r)
      |> put_ci(ci)
      |> Map.put("signal", classify_signal(ci, r))
      |> Map.put("series", series)
      |> maybe_groups(xs, series)
    end
  end

  defp put_ci(result, nil), do: result
  defp put_ci(result, ci), do: Map.put(result, "r_ci95", ci)

  # Per-group outcome stats only when the factor is binary (all values 0/1) —
  # regimen presence, or any hand-built 0/1 factor.
  defp maybe_groups(result, xs, series) do
    if Enum.all?(xs, &(&1 in [0, 1, 0.0, 1.0])) do
      {on, off} = Enum.split_with(series, &(&1["factor"] > 0))
      on_vals = Enum.map(on, & &1["outcome"])
      off_vals = Enum.map(off, & &1["outcome"])
      on_mean = mean(on_vals)
      off_mean = mean(off_vals)

      delta = if is_number(on_mean) and is_number(off_mean), do: r2(on_mean - off_mean)

      Map.put(result, "groups", %{
        "on" => %{"n" => length(on), "mean" => r2(on_mean), "stddev" => r2(stddev(on_vals))},
        "off" => %{"n" => length(off), "mean" => r2(off_mean), "stddev" => r2(stddev(off_vals))},
        "delta" => delta,
        "cohens_d" => cohens_d(on_vals, off_vals)
      })
    else
      result
    end
  end

  @doc """
  Fisher-z 95% confidence interval for a Pearson r at sample size n:
  z = atanh(r), se = 1/sqrt(n - 3), CI = [tanh(z - 1.96*se), tanh(z + 1.96*se)],
  both bounds rounded to 3 decimal places. Defined only for n >= 4 and |r| < 1
  (atanh diverges at r = ±1); returns nil otherwise, including for r = nil.
  """
  def fisher_ci95(r, n) when is_number(r) and is_integer(n) and n >= 4 and abs(r) < 1 do
    z = :math.atanh(r)
    se = 1 / :math.sqrt(n - 3)
    [Float.round(:math.tanh(z - 1.96 * se), 3), Float.round(:math.tanh(z + 1.96 * se), 3)]
  end

  def fisher_ci95(_r, _n), do: nil

  @doc """
  Signal rubric for a correlation result, derived from the Fisher CI + r:
  "undetermined" when no CI could be computed (n < 4, or |r| = 1 where the
  Fisher transform diverges) — the association is unbounded, NOT shown to be
  absent; "none" when a measured CI includes 0 (not distinguishable from zero
  at the 95% level); else by effect size — "weak" when |r| < 0.3, "moderate"
  when |r| < 0.6, "strong" when |r| >= 0.6.
  """
  # No CI (n < 4, or |r| = 1 where the Fisher transform diverges): we could NOT
  # bound the association, so we don't claim there is none — "undetermined" is
  # distinct from "none" (a measured CI that straddles zero). A perfect r = 1 at
  # n = 2 is trivial, not strong; withholding a verdict is the honest call.
  def classify_signal(nil, _r), do: "undetermined"

  def classify_signal([lo, hi], r) do
    cond do
      lo <= 0 and hi >= 0 -> "none"
      abs(r) < 0.3 -> "weak"
      abs(r) < 0.6 -> "moderate"
      true -> "strong"
    end
  end

  # Sample standard deviation (n-1 denominator); nil when n < 2.
  defp stddev([]), do: nil
  defp stddev([_]), do: nil

  defp stddev(xs) do
    m = mean(xs)
    :math.sqrt(Enum.sum(Enum.map(xs, fn x -> (x - m) * (x - m) end)) / (length(xs) - 1))
  end

  # Cohen's d: mean difference over the pooled sample stddev. nil when either
  # group has n < 2 (no within-group variance estimate) or the pooled stddev
  # is 0 (the ratio is undefined).
  defp cohens_d(on_vals, off_vals)
       when length(on_vals) < 2 or length(off_vals) < 2,
       do: nil

  defp cohens_d(on_vals, off_vals) do
    {n1, n2} = {length(on_vals), length(off_vals)}
    {s1, s2} = {stddev(on_vals), stddev(off_vals)}
    pooled = :math.sqrt(((n1 - 1) * s1 * s1 + (n2 - 1) * s2 * s2) / (n1 + n2 - 2))

    if pooled > 0 do
      Float.round((mean(on_vals) - mean(off_vals)) / pooled, 3)
    end
  end

  @doc """
  Pearson correlation coefficient of two equal-length numeric series, pure
  Elixir. Returns nil when either series has zero variance (r is undefined).
  """
  def pearson(xs, ys) when length(xs) == length(ys) do
    n = length(xs)
    sx = Enum.sum(xs)
    sy = Enum.sum(ys)
    sxx = Enum.sum(Enum.map(xs, &(&1 * &1)))
    syy = Enum.sum(Enum.map(ys, &(&1 * &1)))
    sxy = Enum.zip(xs, ys) |> Enum.map(fn {x, y} -> x * y end) |> Enum.sum()

    var_x = n * sxx - sx * sx
    var_y = n * syy - sy * sy

    if var_x <= 0 or var_y <= 0 do
      nil
    else
      Float.round((n * sxy - sx * sy) / :math.sqrt(var_x * var_y), 4)
    end
  end

  # ── factor series ───────────────────────────────────────────────────────────

  defp validate_factor("regimen", item) do
    validate(
      is_binary(item) and String.trim(item) != "",
      "factor \"regimen\" requires regimen_item (the item's name)"
    )
  end

  defp validate_factor(factor, _item) do
    validate(
      factor in @factors,
      "unknown factor: #{factor} (one of #{Enum.join(@factors, ", ")}, or \"regimen\" with regimen_item)"
    )
  end

  defp validate(true, _msg), do: :ok
  defp validate(false, msg), do: {:error, msg}

  defp factor_series("regimen", item, _from, _to) do
    wanted = item |> String.trim() |> String.downcase()
    {items, trunc} = all_regimen_items()

    episodes =
      items
      |> Enum.filter(&(String.downcase(String.trim(&1["name"] || "")) == wanted))
      |> Enum.map(&{&1["started_on"], &1["ended_on"]})

    case episodes do
      [] ->
        tracked =
          items
          |> Enum.map(& &1["name"])
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Enum.sort()

        {:unknown_regimen_item, tracked}

      episodes ->
        {:ok,
         fn d, _by_day ->
           iso = Date.to_iso8601(d)

           active =
             Enum.any?(episodes, fn {started, ended} ->
               is_binary(started) and started <= iso and (is_nil(ended) or ended >= iso)
             end)

           if active, do: 1, else: 0
         end, trunc}
    end
  end

  defp factor_series(factor, _item, _from, _to) do
    {:ok, fn d, by_day -> get_in(by_day, [Date.to_iso8601(d), factor]) end, []}
  end

  # Every regimen item across both kinds, read via the health context's public
  # list (include_ended so past episodes count for their historical days).
  # Episode intervals are matched on the item name, case-insensitively; the
  # full item list doubles as the "tracked" vocabulary for unknown items.
  defp all_regimen_items do
    cap = source_cap()

    {item_lists, truncs} =
      Mcp.Health.regimen_kinds()
      |> Enum.map(fn kind ->
        rows = Mcp.Health.list_regimen_items(kind, %{"include_ended" => true, "limit" => cap})
        {rows, truncation_flags(rows, cap, "regimen")}
      end)
      |> Enum.unzip()

    {List.flatten(item_lists), truncs |> List.flatten() |> Enum.uniq()}
  end

  # ── per-day FACTOR join (null-tolerant: each source merges what it has) ─────

  # Read cap for the capped health reads (activity, biometrics, regimen). The
  # app-env override is a TEST SEAM, not a user knob — floored at Mcp.Health's
  # own max read limit (1000) so the rows==cap truncation heuristic can still
  # fire (a seam value above 1000 would otherwise never be reached, hiding a
  # real truncation happening at 1000).
  defp source_cap, do: min(Application.get_env(:mcp, :insights_source_cap, 1000), 1000)

  # rows == cap is a deliberate heuristic for "this read was probably
  # truncated": a source can return exactly its cap without truncation, in
  # which case the flag is merely cautious — silently under-counting a denser
  # window would be worse than an occasional false positive.
  defp truncation_flags(rows, cap, name), do: if(length(rows) == cap, do: [name], else: [])

  # Factors only — food/activity/body. Outcomes are handled separately because
  # they must never be field-merged across measurement sources. Returns
  # {%{date => metrics}, truncated_source_names}.
  defp factor_metrics_by_day(from_iso, to_iso) do
    {%{}, []}
    |> merge_source(fn -> food_by_day(from_iso, to_iso) end)
    |> merge_source(fn -> active_kcal_by_day(from_iso, to_iso) end)
    |> merge_source(fn -> weight_by_day(from_iso, to_iso) end)
  end

  # A failing source contributes nothing (the join stays null-tolerant) rather
  # than breaking every other factor. Each source fun returns {by_day, trunc}.
  defp merge_source({acc, trunc}, fun) do
    {by_day, t} = fun.()
    {Map.merge(acc, by_day, fn _date, a, b -> Map.merge(a, b) end), trunc ++ t}
  rescue
    _ -> {acc, trunc}
  catch
    # DB-pool checkout timeouts EXIT rather than raise — same isolation.
    :exit, _ -> {acc, trunc}
  end

  defp food_by_day(from, to) do
    by_day =
      Mcp.Food.daily_totals(from, to)
      |> Map.new(fn r ->
        {r["date"], %{"kcal" => r["kcal"], "caffeine_mg" => r["caffeine_mg"]}}
      end)

    {by_day, []}
  end

  defp active_kcal_by_day(from, to) do
    cap = source_cap()
    rows = Mcp.Health.get_activity_events(%{"from" => from, "to" => to, "limit" => cap})

    by_day =
      rows
      |> Enum.group_by(& &1["local_date"])
      |> Map.new(fn {date, events} ->
        total = events |> Enum.map(&(&1["active_kcal"] || 0)) |> Enum.sum()
        {date, %{"active_kcal" => r2(total * 1.0)}}
      end)

    {by_day, truncation_flags(rows, cap, "activity")}
  end

  defp weight_by_day(from, to) do
    # limit 366: an inclusive calendar-year window spans 366 days on leap years.
    %{"series" => series} = Mcp.Body.weight_series(%{"from" => from, "to" => to, "limit" => 366})

    by_day =
      series
      |> Enum.filter(&is_number(&1["weight_kg"]))
      |> Map.new(fn pt -> {pt["local_date"], %{"weight_kg" => pt["weight_kg"]}} end)

    {by_day, []}
  end

  # ── per-day OUTCOME reads, kept SEPARATE per source ─────────────────────────

  # {%{local_date => %{source => %{metric => value}}}, truncated_source_names}.
  # Rows are kept per source (whoop/withings/manual coexist per day); within a
  # single source a stray duplicate day collapses to its latest row (same
  # device, no cross-source mixing). Only non-nil outcome metrics are retained.
  defp biometrics_by_source_day(from_iso, to_iso) do
    cap = source_cap()
    rows = Mcp.Health.get_biometric_daily(%{"from" => from_iso, "to" => to_iso, "limit" => cap})

    bio =
      rows
      |> Enum.group_by(& &1["local_date"])
      |> Map.new(fn {date, day_rows} ->
        by_source =
          day_rows
          |> Enum.group_by(& &1["source"])
          |> Map.new(fn {source, source_rows} ->
            latest = Enum.max_by(source_rows, & &1["updated_at"])

            metrics =
              @outcomes
              |> Map.new(fn k -> {k, latest[k]} end)
              |> then(&:maps.filter(fn _k, v -> v != nil end, &1))

            {source, metrics}
          end)

        {date, by_source}
      end)

    {bio, truncation_flags(rows, cap, "biometrics")}
  rescue
    _ -> {%{}, []}
  end

  # "truncated" is omitted when no capped source hit its cap.
  defp put_truncated(result, []), do: result

  defp put_truncated(result, names),
    do: Map.put(result, "truncated", names |> Enum.uniq() |> Enum.sort())

  # Days (within `iso_dates`) on which each source carries a non-nil value for
  # `metric`, as %{source => count}. Sources with zero such days are absent.
  defp source_counts(bio, iso_dates, metric) do
    for date <- iso_dates,
        {source, metrics} <- Map.get(bio, date, %{}),
        is_number(Map.get(metrics, metric)),
        reduce: %{} do
      acc -> Map.update(acc, source, 1, &(&1 + 1))
    end
  end

  # The single source used for one outcome metric: the pinned `source` when
  # given (nil if it has no data), else the dominant source (most days, ties
  # broken alphabetically), else nil when no source has data.
  defp choose_source(counts, nil) when map_size(counts) == 0, do: nil

  defp choose_source(counts, nil) do
    counts |> Enum.sort_by(fn {source, count} -> {-count, source} end) |> hd() |> elem(0)
  end

  defp choose_source(counts, pin), do: if(Map.has_key?(counts, pin), do: pin, else: nil)

  # correlate resolution: a pinned source with no data for this outcome is a
  # hard error (the normal error envelope), not an empty series.
  defp resolve_outcome_source(counts, nil, _outcome), do: {:ok, choose_source(counts, nil)}

  defp resolve_outcome_source(counts, pin, outcome) do
    if Map.has_key?(counts, pin) do
      {:ok, pin}
    else
      available = counts |> Map.keys() |> Enum.sort()
      listed = if available == [], do: "(none)", else: Enum.join(available, ", ")

      {:error,
       "no #{outcome} data from source '#{pin}' in this window; sources with data: #{listed}"}
    end
  end

  # %{date => value} for one outcome metric from ONE source over `iso_dates`.
  defp outcome_series_map(_bio, _iso_dates, _outcome, nil), do: %{}

  defp outcome_series_map(bio, iso_dates, outcome, source) do
    for date <- iso_dates,
        value = get_in(bio, [date, source, outcome]),
        is_number(value),
        into: %{},
        do: {date, value}
  end

  # Per-metric selection over the window: %{metric => {counts, used_source}}.
  defp outcome_selection(bio, iso_dates, pin) do
    Map.new(@outcomes, fn metric ->
      counts = source_counts(bio, iso_dates, metric)
      {metric, {counts, choose_source(counts, pin)}}
    end)
  end

  # Response-level meta: metric => %{source => day count, "used" => chosen}.
  # Only metrics with a usable source appear.
  defp selection_meta(selection) do
    for {metric, {counts, used}} <- selection, used != nil, into: %{} do
      {metric, Map.put(counts, "used", used)}
    end
  end

  # For one day's per-source outcomes, return {flat, conflicts}: flat carries the
  # chosen source's value per metric; conflicts carries every source's value for
  # a metric ONLY when more than one source reported it that day.
  defp flatten_day_outcomes(day_bio, selection) do
    Enum.reduce(@outcomes, {%{}, %{}}, fn metric, {flat, conflicts} ->
      present =
        for {source, metrics} <- day_bio,
            value = Map.get(metrics, metric),
            is_number(value),
            into: %{},
            do: {source, value}

      {_counts, used} = Map.get(selection, metric, {%{}, nil})

      flat =
        case used && Map.get(present, used) do
          nil -> flat
          value -> Map.put(flat, metric, value)
        end

      conflicts =
        if map_size(present) > 1, do: Map.put(conflicts, metric, present), else: conflicts

      {flat, conflicts}
    end)
  end

  defp mean([]), do: nil
  defp mean(xs), do: Enum.sum(xs) / length(xs)

  defp r2(nil), do: nil
  defp r2(x) when is_float(x), do: Float.round(x, 2)
end
