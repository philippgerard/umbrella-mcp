defmodule Mcp.Food.StatedNutrientProvenance do
  @moduledoc false

  alias Mcp.Food.NutrientBounds

  @version 1
  @max_encoded_bytes 4_096
  @nutrient_fields %{
    "kcal" => "kcal_per_100g",
    "protein_g" => "protein_per_100g",
    "carbs_g" => "carbs_per_100g",
    "fat_g" => "fat_per_100g",
    "sugar_g" => "sugar_per_100g",
    "fiber_g" => "fiber_per_100g",
    "sodium_mg" => "sodium_per_100g",
    "water_ml" => "water_per_100g",
    "caffeine_mg" => "caffeine_per_100g",
    "alcohol_g" => "alcohol_per_100g"
  }

  @entry_keys MapSet.new([
                "authority",
                "value",
                "stated_value",
                "basis",
                "basis_unit",
                "serving_size",
                "normalization_density_g_per_ml"
              ])

  @doc "Build bounded, field-scoped owner authority from an accepted stated label."
  def from_label(label, normalized_per_100g, density_g_per_ml \\ nil)

  def from_label(label, normalized_per_100g, density_g_per_ml)
      when is_map(label) and is_map(normalized_per_100g) do
    basis = label["basis"]
    basis_unit = label["basis_unit"] || "mass"

    if label["confidence"] not in ["medium", "high"] do
      nil
    else
      build(label, normalized_per_100g, density_g_per_ml, basis, basis_unit)
    end
  end

  def from_label(_label, _normalized_per_100g, _density_g_per_ml), do: nil

  defp build(label, normalized_per_100g, density_g_per_ml, basis, basis_unit) do
    fields =
      Enum.reduce(@nutrient_fields, %{}, fn {consumed_field, per_100g_field}, acc ->
        stated_value = label[consumed_field]
        normalized_value = normalized_per_100g[per_100g_field]

        accepted? =
          NutrientBounds.valid_stated?(consumed_field, stated_value, basis) and
            (basis == "total" or
               NutrientBounds.valid_per_100g?(per_100g_field, normalized_value))

        if accepted? do
          {authority, value} =
            if basis == "total",
              do: {"consumed_total", stated_value},
              else: {"normalized_per_100g", normalized_value}

          Map.put(acc, consumed_field, %{
            "authority" => authority,
            "value" => value,
            "stated_value" => stated_value,
            "basis" => basis,
            "basis_unit" => basis_unit,
            "serving_size" => label["serving_g"],
            "normalization_density_g_per_ml" => density_g_per_ml
          })
        else
          acc
        end
      end)

    validate(%{"version" => @version, "fields" => fields})
  end

  @doc "Decode and validate a persisted provenance payload. Invalid data has no authority."
  def decode(nil), do: nil

  def decode(value) when is_map(value), do: validate(value)

  def decode(value) when is_binary(value) and byte_size(value) <= @max_encoded_bytes do
    case Jason.decode(value) do
      {:ok, decoded} -> validate(decoded)
      _ -> nil
    end
  end

  def decode(_value), do: nil

  @doc "Encode only a valid, bounded payload."
  def encode(value) do
    with %{} = valid <- decode(value),
         encoded <- Jason.encode!(valid),
         true <- byte_size(encoded) <= @max_encoded_bytes do
      encoded
    else
      _ -> nil
    end
  end

  def present?(value), do: is_map(decode(value))

  @doc "Merge field authority, preferring claims from the fresh analysis."
  def merge(prior, fresh) do
    case {decode(prior), decode(fresh)} do
      {nil, nil} ->
        nil

      {%{} = prior, nil} ->
        prior

      {nil, %{} = fresh} ->
        fresh

      {%{"fields" => prior_fields}, %{"fields" => fresh_fields}} ->
        validate(%{"version" => @version, "fields" => Map.merge(prior_fields, fresh_fields)})
    end
  end

  @doc "Apply field-scoped authority without freezing any untouched nutrient."
  def apply_to_row(row, provenance) when is_map(row) do
    case decode(provenance) do
      %{"fields" => fields} ->
        Enum.reduce(fields, row, fn {consumed_field, claim}, acc ->
          apply_claim(acc, consumed_field, @nutrient_fields[consumed_field], claim)
        end)

      nil ->
        row
    end
  end

  defp apply_claim(row, consumed_field, per_100g_field, %{
         "authority" => "normalized_per_100g",
         "value" => value
       }) do
    consumed = scale_normalized(consumed_field, value, row["portion_g"])

    row
    |> Map.put(per_100g_field, value)
    |> Map.put(consumed_field, hydration_value(row, consumed_field, consumed))
  end

  defp apply_claim(row, consumed_field, per_100g_field, %{
         "authority" => "consumed_total",
         "value" => value
       }) do
    per_100g = normalize_total(consumed_field, value, row["portion_g"])

    row
    |> Map.put(per_100g_field, per_100g)
    |> Map.put(consumed_field, hydration_value(row, consumed_field, value))
  end

  defp scale_normalized(field, value, portion_g) do
    case NutrientBounds.scale_per_100g(field, value, portion_g) do
      {:ok, consumed} -> Float.round(consumed * 1.0, 1)
      :error -> nil
    end
  end

  defp normalize_total(_field, 0, _portion_g), do: 0

  defp normalize_total(field, value, portion_g) do
    case NutrientBounds.normalize_consumed(field, value, portion_g) do
      {:ok, per_100g} -> Float.round(per_100g * 1.0, 6)
      :error -> nil
    end
  end

  defp hydration_value(%{"identity_kind" => kind}, "water_ml", _value)
       when kind != "liquid",
       do: nil

  defp hydration_value(_row, _field, value), do: value

  defp validate(%{"version" => @version, "fields" => fields} = value)
       when is_map(fields) and map_size(fields) > 0 and
              map_size(fields) <= map_size(@nutrient_fields) do
    valid_top_level? = MapSet.new(Map.keys(value)) == MapSet.new(["version", "fields"])

    valid_fields? =
      Enum.all?(fields, fn {field, claim} ->
        Map.has_key?(@nutrient_fields, field) and valid_claim?(field, claim)
      end)

    if valid_top_level? and valid_fields?, do: value, else: nil
  end

  defp validate(_value), do: nil

  defp valid_claim?(field, claim) when is_map(claim) do
    MapSet.new(Map.keys(claim)) == @entry_keys and
      valid_authority?(claim["authority"], claim["basis"]) and
      claim["basis_unit"] in ["mass", "volume"] and
      valid_authority_value?(field, claim["authority"], claim["value"]) and
      NutrientBounds.valid_stated?(field, claim["stated_value"], claim["basis"]) and
      valid_optional_serving?(claim["serving_size"]) and
      valid_optional_density?(claim["normalization_density_g_per_ml"])
  end

  defp valid_claim?(_field, _claim), do: false

  defp valid_authority?("consumed_total", "total"), do: true

  defp valid_authority?("normalized_per_100g", basis)
       when basis in ["per_100g", "per_serving"],
       do: true

  defp valid_authority?(_authority, _basis), do: false

  defp valid_authority_value?(field, "consumed_total", value),
    do: NutrientBounds.valid_consumed?(field, value)

  defp valid_authority_value?(field, "normalized_per_100g", value),
    do: NutrientBounds.valid_per_100g?(field, value)

  defp valid_authority_value?(_field, _authority, _value), do: false

  defp valid_optional_serving?(nil), do: true
  defp valid_optional_serving?(value), do: NutrientBounds.valid_serving?(value)

  defp valid_optional_density?(nil), do: true
  defp valid_optional_density?(value), do: NutrientBounds.valid_density?(value)
end
