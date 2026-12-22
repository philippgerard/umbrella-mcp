defmodule Mcp.Insights.Statistics do
  @moduledoc """
  Pure, deterministic statistical helpers for pattern discovery.

  The v2 scanner uses rank residuals rather than raw levels. Calendar trend,
  annual seasonality, weekday, and sufficiently observed travel state are
  removed with a small ridge-stabilized least-squares model, after which an
  AR(1) prewhitening step reduces serial persistence. No source observations
  leave the caller and this module performs no persistence.
  """

  @ridge 1.0e-8
  @pivot_epsilon 1.0e-10
  @travel_coverage 0.8
  @max_ar 0.95

  # Daily feature values are bounded at the statistical consumer rather than at
  # individual providers so adopted legacy rows and every current source receive
  # the same protection. 1e12 leaves orders of magnitude of headroom for the
  # supported daily aggregates while keeping all current 366-day model
  # intermediates far below the IEEE-754 overflow range.
  @max_observation_magnitude 1.0e12

  @type row :: %{
          required(:date) => Date.t(),
          required(:factor) => number(),
          required(:outcome) => number(),
          optional(:travel) => number() | nil
        }

  @doc """
  Return raw and adjusted association statistics plus the transformed series
  used by deterministic null inference.
  """
  @spec evaluate([row()], keyword()) :: {:ok, map()} | {:error, atom()}
  def evaluate(rows, opts \\ [])

  def evaluate(rows, opts) when is_list(rows) do
    with :ok <- validate_rows(rows),
         :ok <- require_pairs(rows),
         rows = Enum.sort_by(rows, & &1.date, Date),
         xs = Enum.map(rows, &(&1.factor * 1.0)),
         ys = Enum.map(rows, &(&1.outcome * 1.0)),
         raw_pearson when is_number(raw_pearson) <- pearson(xs, ys),
         raw_spearman when is_number(raw_spearman) <- spearman(xs, ys),
         design <- nuisance_design(rows, opts),
         {:ok, factor_residuals} <- adjusted_rank_residuals(xs, design.matrix),
         {:ok, outcome_residuals} <- adjusted_rank_residuals(ys, design.matrix),
         adjusted_level when is_number(adjusted_level) <-
           pearson(factor_residuals, outcome_residuals),
         factor_series <-
           maybe_prewhiten(
             Enum.map(rows, & &1.date),
             factor_residuals,
             Keyword.get(opts, :factor_kind, "continuous")
           ),
         outcome_series <- prewhiten(Enum.map(rows, & &1.date), outcome_residuals),
         adjusted when is_number(adjusted) <- pearson(factor_series.values, outcome_series.values) do
      {:ok,
       %{
         raw_pearson_r: raw_pearson,
         raw_spearman_r: raw_spearman,
         adjusted_level_r: adjusted_level,
         adjusted_r: adjusted,
         xs: factor_series.values,
         ys: outcome_series.values,
         factor_ar1: factor_series.ar1,
         outcome_ar1: outcome_series.ar1,
         travel_adjusted: design.travel_adjusted,
         travel_coverage: design.travel_coverage
       }}
    else
      {:error, reason} -> {:error, reason}
      nil -> {:error, :zero_variance}
    end
  end

  def evaluate(_rows, _opts), do: {:error, :invalid_rows}

  defp validate_rows(rows) do
    Enum.reduce_while(rows, :ok, fn
      %{date: %Date{}, factor: factor, outcome: outcome} = row, :ok ->
        travel = Map.get(row, :travel)

        cond do
          not is_number(factor) or not is_number(outcome) or
              (not is_nil(travel) and not is_number(travel)) ->
            {:halt, {:error, :invalid_rows}}

          not safe_observation?(factor) or not safe_observation?(outcome) or
              (not is_nil(travel) and not safe_observation?(travel)) ->
            {:halt, {:error, :unsafe_observation}}

          true ->
            {:cont, :ok}
        end

      _row, :ok ->
        {:halt, {:error, :invalid_rows}}
    end)
  end

  defp require_pairs(rows) when length(rows) < 3, do: {:error, :insufficient_pairs}
  defp require_pairs(_rows), do: :ok

  defp safe_observation?(value) do
    value >= -@max_observation_magnitude and value <= @max_observation_magnitude
  end

  @doc "Midranks with average ranks for ties."
  @spec midranks([number()]) :: [float()]
  def midranks(values) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.sort_by(fn {value, _index} -> value end)
    |> Enum.chunk_by(fn {value, _index} -> value end)
    |> Enum.reduce({%{}, 1}, fn group, {ranked, next_rank} ->
      size = length(group)
      average_rank = (next_rank + next_rank + size - 1) / 2

      ranked =
        Enum.reduce(group, ranked, fn {_value, original_index}, acc ->
          Map.put(acc, original_index, average_rank * 1.0)
        end)

      {ranked, next_rank + size}
    end)
    |> elem(0)
    |> then(fn ranks ->
      case length(values) do
        0 -> []
        count -> for index <- 0..(count - 1), do: Map.fetch!(ranks, index)
      end
    end)
  end

  @doc "Pearson correlation, or nil when either side has zero variance."
  @spec pearson([number()], [number()]) :: float() | nil
  def pearson(xs, ys) when length(xs) == length(ys) and length(xs) >= 3 do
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

  def pearson(_xs, _ys), do: nil

  @doc "Spearman correlation implemented as Pearson correlation of midranks."
  @spec spearman([number()], [number()]) :: float() | nil
  def spearman(xs, ys) when length(xs) == length(ys) do
    pearson(midranks(xs), midranks(ys))
  end

  def spearman(_xs, _ys), do: nil

  defp nuisance_design(rows, opts) do
    first_date = rows |> List.first() |> Map.fetch!(:date)
    last_date = rows |> List.last() |> Map.fetch!(:date)
    span = max(Date.diff(last_date, first_date), 1)
    travel_values = Enum.map(rows, &Map.get(&1, :travel))
    travel_observed = Enum.count(travel_values, &is_number/1)
    travel_coverage = travel_observed / length(rows)

    travel_adjusted =
      Keyword.get(opts, :factor_id) != "location.travel_day" and
        travel_coverage >= Keyword.get(opts, :travel_coverage, @travel_coverage) and
        travel_values |> Enum.filter(&is_number/1) |> Enum.uniq() |> length() > 1

    matrix =
      Enum.map(rows, fn row ->
        elapsed = Date.diff(row.date, first_date)
        t = 2.0 * elapsed / span - 1.0
        day = Date.day_of_year(row.date)
        annual = 2.0 * :math.pi() * (day - 1) / 365.2425
        weekday = Date.day_of_week(row.date)

        base =
          [1.0, t, t * t, :math.sin(annual), :math.cos(annual)] ++
            for(value <- 1..6, do: if(weekday == value, do: 1.0, else: 0.0))

        if travel_adjusted do
          travel = Map.get(row, :travel)

          base ++
            [
              if(is_number(travel), do: travel * 1.0, else: 0.0),
              if(is_nil(travel), do: 1.0, else: 0.0)
            ]
        else
          base
        end
      end)

    %{matrix: matrix, travel_adjusted: travel_adjusted, travel_coverage: travel_coverage}
  end

  defp residualize(values, matrix) do
    with {:ok, coefficients} <- ridge_coefficients(matrix, values) do
      residuals =
        Enum.zip(matrix, values)
        |> Enum.map(fn {row, value} -> value - dot(row, coefficients) end)

      {:ok, residuals}
    end
  end

  # Removing additive calendar structure before ranking avoids leaving the
  # triangular-wave artifact produced when a strong sinusoid is ranked. The
  # second residualization keeps the final statistic a partial rank
  # association while winsorization bounds the influence of raw-scale outliers.
  defp adjusted_rank_residuals(values, matrix) do
    with {:ok, level_residuals} <- residualize(winsorize(values), matrix),
         {:ok, rank_residuals} <- residualize(midranks(level_residuals), matrix) do
      {:ok, rank_residuals}
    end
  end

  defp winsorize([]), do: []

  defp winsorize(values) do
    sorted = Enum.sort(values)
    last_index = length(sorted) - 1
    lower = Enum.at(sorted, floor(last_index * 0.05))
    upper = Enum.at(sorted, ceil(last_index * 0.95))
    Enum.map(values, &(&1 |> max(lower) |> min(upper)))
  end

  defp ridge_coefficients([], _values), do: {:error, :nuisance_fit_failed}

  defp ridge_coefficients(matrix, values) do
    width = matrix |> List.first() |> length()

    gram =
      for i <- 0..(width - 1) do
        for j <- 0..(width - 1) do
          Enum.reduce(matrix, 0.0, fn row, acc -> acc + Enum.at(row, i) * Enum.at(row, j) end) +
            if(i == j, do: @ridge, else: 0.0)
        end
      end

    rhs =
      for i <- 0..(width - 1) do
        Enum.zip(matrix, values)
        |> Enum.reduce(0.0, fn {row, value}, acc -> acc + Enum.at(row, i) * value end)
      end

    solve(gram, rhs)
  end

  defp solve(matrix, rhs) do
    width = length(rhs)
    augmented = Enum.zip_with(matrix, rhs, fn row, value -> row ++ [value] end)

    result =
      Enum.reduce_while(0..(width - 1), augmented, fn column, rows ->
        pivot_index =
          column..(width - 1)
          |> Enum.max_by(fn index -> abs(rows |> Enum.at(index) |> Enum.at(column)) end)

        pivot = rows |> Enum.at(pivot_index) |> Enum.at(column)

        if abs(pivot) < @pivot_epsilon do
          {:halt, :singular}
        else
          rows = swap(rows, column, pivot_index)
          pivot_row = rows |> Enum.at(column) |> Enum.map(&(&1 / pivot))
          rows = List.replace_at(rows, column, pivot_row)

          rows =
            rows
            |> Enum.with_index()
            |> Enum.map(fn
              {row, ^column} ->
                row

              {row, _index} ->
                factor = Enum.at(row, column)

                Enum.zip_with(row, pivot_row, fn value, pivot_value ->
                  value - factor * pivot_value
                end)
            end)

          {:cont, rows}
        end
      end)

    case result do
      :singular -> {:error, :nuisance_fit_failed}
      rows -> {:ok, Enum.map(rows, &List.last/1)}
    end
  end

  defp swap(rows, same, same), do: rows

  defp swap(rows, left, right) do
    left_row = Enum.at(rows, left)
    right_row = Enum.at(rows, right)

    rows
    |> List.replace_at(left, right_row)
    |> List.replace_at(right, left_row)
  end

  defp maybe_prewhiten(_dates, residuals, "binary"), do: %{values: residuals, ar1: nil}
  defp maybe_prewhiten(dates, residuals, _kind), do: prewhiten(dates, residuals)

  defp prewhiten(dates, values) do
    consecutive =
      Enum.zip(dates, values)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [{prior_date, prior}, {date, current}] ->
        if Date.diff(date, prior_date) == 1, do: [{prior, current}], else: []
      end)

    denominator =
      Enum.reduce(consecutive, 0.0, fn {prior, _current}, acc -> acc + prior * prior end)

    ar1 =
      if denominator > 0 do
        numerator =
          Enum.reduce(consecutive, 0.0, fn {prior, current}, acc -> acc + prior * current end)

        (numerator / denominator) |> max(-@max_ar) |> min(@max_ar)
      else
        0.0
      end

    transformed =
      Enum.zip(dates, values)
      |> Enum.map_reduce(nil, fn {date, value}, previous ->
        innovation =
          case previous do
            {prior_date, prior_value} ->
              if Date.diff(date, prior_date) == 1,
                do: value - ar1 * prior_value,
                else: value

            _other ->
              value
          end

        {innovation, {date, value}}
      end)
      |> elem(0)

    %{values: transformed, ar1: ar1}
  end

  defp dot(left, right) do
    Enum.zip(left, right)
    |> Enum.reduce(0.0, fn {a, b}, acc -> acc + a * b end)
  end
end
