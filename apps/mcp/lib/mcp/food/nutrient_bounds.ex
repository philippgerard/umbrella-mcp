defmodule Mcp.Food.NutrientBounds do
  @moduledoc false

  # These are deliberately operational as well as physical bounds. They cover
  # ordinary foods, drinks, bulk recipes, and labelled portions while keeping
  # every later multiplication comfortably finite. Runtime checks remain the
  # authority; JSON schemas mirror them where a basis-independent maximum can
  # be expressed.
  @portion_min 0.001
  @portion_max 100_000
  @density_min 0.001
  @density_max 20

  @fields %{
    "kcal" => {"kcal_per_100g", 950, 950_000},
    "protein_g" => {"protein_per_100g", 105, 105_000},
    "carbs_g" => {"carbs_per_100g", 105, 105_000},
    "fat_g" => {"fat_per_100g", 105, 105_000},
    "sugar_g" => {"sugar_per_100g", 105, 105_000},
    "fiber_g" => {"fiber_per_100g", 105, 105_000},
    "sodium_mg" => {"sodium_per_100g", 100_000, 100_000_000},
    # A per-100ml claim can legitimately normalize above 100ml/100g for a
    # liquid whose density is below 1g/ml. Aggregate verifier mass checks still
    # apply the tighter physical constraint to atomic corrected vectors.
    "water_ml" => {"water_per_100g", 200, 200_000},
    "caffeine_mg" => {"caffeine_per_100g", 100_000, 100_000_000},
    "alcohol_g" => {"alcohol_per_100g", 105, 105_000}
  }

  @per_100g_to_consumed Map.new(@fields, fn {consumed, {per_100g, _per_max, _total_max}} ->
                          {per_100g, consumed}
                        end)

  def portion_min, do: @portion_min
  def portion_max, do: @portion_max
  def density_min, do: @density_min
  def density_max, do: @density_max

  def consumed_fields, do: Map.keys(@fields)
  def per_100g_fields, do: Map.keys(@per_100g_to_consumed)

  def per_100g_field(consumed_field) do
    case Map.get(@fields, normalize_field(consumed_field)) do
      {per_100g, _per_max, _total_max} -> per_100g
      nil -> nil
    end
  end

  def consumed_field(per_100g_field),
    do: Map.get(@per_100g_to_consumed, normalize_field(per_100g_field))

  def per_100g_max(field) do
    with consumed when is_binary(consumed) <- as_consumed_field(field),
         {_per_100g, maximum, _total_max} <- Map.fetch!(@fields, consumed) do
      maximum
    else
      _ -> nil
    end
  end

  def consumed_max(field) do
    with consumed when is_binary(consumed) <- as_consumed_field(field),
         {_per_100g, _per_max, maximum} <- Map.fetch!(@fields, consumed) do
      maximum
    else
      _ -> nil
    end
  end

  def valid_portion?(value), do: bounded?(value, @portion_min, @portion_max)
  def valid_serving?(value), do: valid_portion?(value)
  def valid_density?(value), do: bounded?(value, @density_min, @density_max)

  def valid_per_100g?(field, value) do
    case per_100g_max(field) do
      nil -> false
      maximum -> bounded?(value, 0, maximum)
    end
  end

  def valid_optional_per_100g?(_field, nil), do: true
  def valid_optional_per_100g?(field, value), do: valid_per_100g?(field, value)

  def valid_consumed?(field, value) do
    case consumed_max(field) do
      nil -> false
      maximum -> bounded?(value, 0, maximum)
    end
  end

  def valid_optional_consumed?(_field, nil), do: true
  def valid_optional_consumed?(field, value), do: valid_consumed?(field, value)

  @doc "Whether every present field in a supported per-100g vector is bounded."
  def valid_per_100g_vector?(values) when is_map(values) do
    Enum.all?(@per_100g_to_consumed, fn {per_100g_field, _consumed_field} ->
      valid_optional_per_100g?(per_100g_field, values[per_100g_field])
    end)
  end

  def valid_per_100g_vector?(_values), do: false

  @doc "Drop unsupported and invalid fields from a per-100g vector.

  Returns `{sanitized, valid?}` so provider callers can persist the bounded
  subset while lowering confidence whenever the original vector was malformed.
  "
  def sanitize_per_100g(values) when is_map(values) do
    sanitized =
      Enum.reduce(@per_100g_to_consumed, %{}, fn {per_100g_field, _consumed_field}, acc ->
        value = values[per_100g_field]

        if valid_optional_per_100g?(per_100g_field, value),
          do: Map.put(acc, per_100g_field, value),
          else: Map.put(acc, per_100g_field, nil)
      end)

    {sanitized, valid_per_100g_vector?(values)}
  end

  def sanitize_per_100g(_values), do: {%{}, false}

  @doc "Validate a raw stated value according to the basis in which it was supplied."
  def valid_stated?(field, value, "per_100g"), do: valid_per_100g?(field, value)

  def valid_stated?(field, value, basis) when basis in ["per_serving", "total"],
    do: valid_consumed?(field, value)

  def valid_stated?(_field, _value, _basis), do: false

  @doc "Safely scale a bounded per-100g value to a bounded consumed amount."
  def scale_per_100g(field, value, portion) do
    with true <- valid_per_100g?(field, value),
         true <- valid_portion?(portion),
         scaled <- value * portion / 100,
         true <- valid_consumed?(field, scaled) do
      {:ok, scaled}
    else
      _ -> :error
    end
  end

  @doc "Safely normalize a bounded consumed amount onto a per-100g basis."
  def normalize_consumed(field, value, portion) do
    with true <- valid_consumed?(field, value),
         true <- valid_portion?(portion),
         normalized <- value * 100 / portion,
         true <- valid_per_100g?(field, normalized) do
      {:ok, normalized}
    else
      _ -> :error
    end
  end

  @doc "JSON-schema leaf for portions and serving sizes."
  def portion_schema(nullable? \\ false) do
    numeric_schema(@portion_min, @portion_max, nullable?)
  end

  @doc "JSON-schema leaf for a per-100g nutrient."
  def per_100g_schema(field, nullable? \\ false) do
    numeric_schema(0, per_100g_max(field), nullable?)
  end

  @doc "JSON-schema leaf for a basis-dependent stated nutrient.

  A strict JSON schema cannot make a property's maximum depend on a sibling
  `basis` property, so it admits the consumed-total ceiling. Runtime parsing
  applies the tighter per-100g maximum when that basis is selected.
  "
  def stated_schema(field, nullable? \\ true) do
    numeric_schema(0, consumed_max(field), nullable?)
  end

  @doc "Peri type mirroring the runtime portion bounds."
  def portion_peri_type do
    {:either,
     {
       {:float, [gte: @portion_min, lte: @portion_max]},
       {:integer, [gte: 1, lte: @portion_max]}
     }}
  end

  @doc "Peri type mirroring one consumed nutrient's runtime bounds."
  def consumed_peri_type(field) do
    maximum = consumed_max(field)

    {:either,
     {
       {:float, [gte: 0, lte: maximum]},
       {:integer, [gte: 0, lte: maximum]}
     }}
  end

  defp numeric_schema(minimum, maximum, nullable?) do
    %{
      "type" => if(nullable?, do: ["number", "null"], else: "number"),
      "minimum" => minimum,
      "maximum" => maximum
    }
  end

  defp as_consumed_field(field) do
    normalized = normalize_field(field)

    cond do
      Map.has_key?(@fields, normalized) -> normalized
      true -> Map.get(@per_100g_to_consumed, normalized)
    end
  end

  defp normalize_field(field) when is_atom(field), do: Atom.to_string(field)
  defp normalize_field(field) when is_binary(field), do: field
  defp normalize_field(_field), do: nil

  defp bounded?(value, minimum, maximum),
    do: is_number(value) and value >= minimum and value <= maximum
end
