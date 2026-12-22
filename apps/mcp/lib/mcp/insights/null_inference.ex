defmodule Mcp.Insights.NullInference do
  @moduledoc """
  Deterministic circular-shift max-statistic inference for daily pattern series.

  Circular shifts preserve each transformed outcome's marginal distribution and
  serial ordering while breaking its calendar alignment with a factor. Taking
  the maximum statistic at each shift supplies a scan-wide family-wise null.
  """

  alias Mcp.Insights.Statistics

  @doc """
  Add family-wise empirical p-values to keyed hypotheses.

  Each hypothesis needs `:key`, `:xs`, `:ys`, and `:observed`. For `:signed`
  inference it also needs `:sign` (`1.0` or `-1.0`).
  """
  @spec max_t([map()], keyword()) :: %{p_values: map(), shifts: non_neg_integer()}
  def max_t(hypotheses, opts \\ [])

  def max_t(hypotheses, opts) when is_list(hypotheses) do
    hypotheses = Enum.filter(hypotheses, &valid?/1)

    case hypotheses do
      [] ->
        %{p_values: %{}, shifts: 0}

      _rows ->
        requested = max(Keyword.get(opts, :shifts, 127), 1)
        shortest = hypotheses |> Enum.map(&length(&1.ys)) |> Enum.min()
        shift_count = min(requested, shortest - 1)
        mode = Keyword.get(opts, :mode, :two_sided)

        maxima =
          for index <- 1..shift_count do
            hypotheses
            |> Enum.map(&null_statistic(&1, index, shift_count, mode))
            |> Enum.filter(&is_number/1)
            |> case do
              [] -> 0.0
              values -> Enum.max(values)
            end
          end

        p_values =
          Map.new(hypotheses, fn hypothesis ->
            observed = observed_statistic(hypothesis, mode)
            exceedances = Enum.count(maxima, &(&1 >= observed))
            {hypothesis.key, (1 + exceedances) / (shift_count + 1)}
          end)

        %{p_values: p_values, shifts: shift_count}
    end
  end

  def max_t(_hypotheses, _opts), do: %{p_values: %{}, shifts: 0}

  defp valid?(%{key: _key, xs: xs, ys: ys, observed: observed}) do
    length(xs) == length(ys) and length(xs) >= 3 and is_number(observed)
  end

  defp valid?(_hypothesis), do: false

  defp null_statistic(hypothesis, index, shift_count, mode) do
    shift = shift_for(index, shift_count, length(hypothesis.ys))
    shifted = rotate(hypothesis.ys, shift)

    case Statistics.pearson(hypothesis.xs, shifted) do
      nil -> nil
      value -> transform(value, hypothesis, mode)
    end
  end

  defp observed_statistic(hypothesis, mode), do: transform(hypothesis.observed, hypothesis, mode)
  defp transform(value, _hypothesis, :two_sided), do: abs(value)
  defp transform(value, hypothesis, :signed), do: value * Map.get(hypothesis, :sign, 1.0)

  defp shift_for(index, shift_count, length) do
    (index * length / (shift_count + 1))
    |> round()
    |> max(1)
    |> min(length - 1)
  end

  defp rotate(values, shift), do: Enum.drop(values, shift) ++ Enum.take(values, shift)
end
