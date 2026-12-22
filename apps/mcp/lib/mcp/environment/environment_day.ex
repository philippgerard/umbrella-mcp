defmodule Mcp.Environment.EnvironmentDay do
  @moduledoc "An information-stack-local daily aggregate derived from persisted environmental hours."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:local_date, :string, autogenerate: false}
  @aggregate_fields ~w(sunshine_hours daylight_hours temperature_min_c temperature_mean_c temperature_max_c apparent_temperature_min_c apparent_temperature_mean_c apparent_temperature_max_c precipitation_sum_mm european_aqi_mean european_aqi_max pm2_5_mean_ug_m3 pm2_5_max_ug_m3 pm10_mean_ug_m3 pm10_max_ug_m3 nitrogen_dioxide_mean_ug_m3 nitrogen_dioxide_max_ug_m3 ozone_mean_ug_m3 ozone_max_ug_m3 alder_pollen_max_grains_m3 birch_pollen_max_grains_m3 grass_pollen_max_grains_m3 mugwort_pollen_max_grains_m3 olive_pollen_max_grains_m3 ragweed_pollen_max_grains_m3)a
  @coverage_fields ~w(location_hours weather_hours air_quality_hours pollen_hours)a
  @fields [
            :local_date,
            :primary_place_id,
            :locations,
            :missing,
            :provider,
            :attribution,
            :modeled,
            :updated_at
          ] ++
            @aggregate_fields ++ @coverage_fields
  @non_negative_fields ~w(sunshine_hours daylight_hours precipitation_sum_mm european_aqi_mean european_aqi_max pm2_5_mean_ug_m3 pm2_5_max_ug_m3 pm10_mean_ug_m3 pm10_max_ug_m3 nitrogen_dioxide_mean_ug_m3 nitrogen_dioxide_max_ug_m3 ozone_mean_ug_m3 ozone_max_ug_m3 alder_pollen_max_grains_m3 birch_pollen_max_grains_m3 grass_pollen_max_grains_m3 mugwort_pollen_max_grains_m3 olive_pollen_max_grains_m3 ragweed_pollen_max_grains_m3 location_hours weather_hours air_quality_hours pollen_hours)a

  schema "environment_days" do
    field :primary_place_id, :integer
    field :locations, {:array, :map}, default: []
    field :sunshine_hours, :float
    field :daylight_hours, :float
    field :temperature_min_c, :float
    field :temperature_mean_c, :float
    field :temperature_max_c, :float
    field :apparent_temperature_min_c, :float
    field :apparent_temperature_mean_c, :float
    field :apparent_temperature_max_c, :float
    field :precipitation_sum_mm, :float
    field :european_aqi_mean, :float
    field :european_aqi_max, :float
    field :pm2_5_mean_ug_m3, :float
    field :pm2_5_max_ug_m3, :float
    field :pm10_mean_ug_m3, :float
    field :pm10_max_ug_m3, :float
    field :nitrogen_dioxide_mean_ug_m3, :float
    field :nitrogen_dioxide_max_ug_m3, :float
    field :ozone_mean_ug_m3, :float
    field :ozone_max_ug_m3, :float
    field :alder_pollen_max_grains_m3, :float
    field :birch_pollen_max_grains_m3, :float
    field :grass_pollen_max_grains_m3, :float
    field :mugwort_pollen_max_grains_m3, :float
    field :olive_pollen_max_grains_m3, :float
    field :ragweed_pollen_max_grains_m3, :float
    field :location_hours, :integer, default: 0
    field :weather_hours, :integer, default: 0
    field :air_quality_hours, :integer, default: 0
    field :pollen_hours, :integer, default: 0
    field :missing, {:array, :string}, default: []
    field :provider, :string
    field :attribution, :string
    field :modeled, :boolean, default: true
    field :updated_at, :integer
  end

  def changeset(environment_day, attrs) do
    environment_day
    |> cast(attrs, @fields)
    |> validate_required([
      :local_date,
      :primary_place_id,
      :locations,
      :location_hours,
      :weather_hours,
      :air_quality_hours,
      :pollen_hours,
      :provider,
      :attribution,
      :modeled,
      :updated_at
    ])
    |> validate_number(:primary_place_id, greater_than: 0)
    |> validate_number(:sunshine_hours, greater_than_or_equal_to: 0, less_than_or_equal_to: 25)
    |> validate_number(:daylight_hours, greater_than_or_equal_to: 0, less_than_or_equal_to: 25)
    |> validate_number(:temperature_min_c,
      greater_than_or_equal_to: -100,
      less_than_or_equal_to: 70
    )
    |> validate_number(:temperature_mean_c,
      greater_than_or_equal_to: -100,
      less_than_or_equal_to: 70
    )
    |> validate_number(:temperature_max_c,
      greater_than_or_equal_to: -100,
      less_than_or_equal_to: 70
    )
    |> validate_number(:apparent_temperature_min_c,
      greater_than_or_equal_to: -120,
      less_than_or_equal_to: 80
    )
    |> validate_number(:apparent_temperature_mean_c,
      greater_than_or_equal_to: -120,
      less_than_or_equal_to: 80
    )
    |> validate_number(:apparent_temperature_max_c,
      greater_than_or_equal_to: -120,
      less_than_or_equal_to: 80
    )
    |> validate_number(:updated_at, greater_than_or_equal_to: 0)
    |> validate_non_negative(@non_negative_fields)
    |> validate_date()
    |> validate_temperature_order(:temperature_min_c, :temperature_mean_c, :temperature_max_c)
    |> validate_temperature_order(
      :apparent_temperature_min_c,
      :apparent_temperature_mean_c,
      :apparent_temperature_max_c
    )
  end

  def fields, do: @fields

  defp validate_non_negative(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, acc ->
      validate_number(acc, field, greater_than_or_equal_to: 0)
    end)
  end

  defp validate_date(changeset) do
    validate_change(changeset, :local_date, fn :local_date, value ->
      case Date.from_iso8601(value) do
        {:ok, _} -> []
        _ -> [local_date: "must be an ISO 8601 calendar date"]
      end
    end)
  end

  defp validate_temperature_order(changeset, min_field, mean_field, max_field) do
    min = get_field(changeset, min_field)
    mean = get_field(changeset, mean_field)
    max = get_field(changeset, max_field)

    cond do
      not is_nil(min) and not is_nil(max) and min > max ->
        add_error(changeset, max_field, "must be greater than or equal to #{min_field}")

      not is_nil(mean) and not is_nil(min) and mean < min ->
        add_error(changeset, mean_field, "must be greater than or equal to #{min_field}")

      not is_nil(mean) and not is_nil(max) and mean > max ->
        add_error(changeset, mean_field, "must be less than or equal to #{max_field}")

      true ->
        changeset
    end
  end
end
