defmodule Mcp.Environment.EnvironmentHour do
  @moduledoc "Provider weather, air-quality, and pollen values for one place and UTC hour."
  use Ecto.Schema
  import Ecto.Changeset

  @weather_fields ~w(temperature_2m apparent_temperature relative_humidity_2m precipitation rain snowfall weather_code cloud_cover wind_speed_10m wind_gusts_10m is_day sunshine_duration shortwave_radiation)a
  @air_fields ~w(european_aqi pm10 pm2_5 carbon_monoxide nitrogen_dioxide sulphur_dioxide ozone aerosol_optical_depth dust uv_index)a
  @pollen_fields ~w(alder_pollen birch_pollen grass_pollen mugwort_pollen olive_pollen ragweed_pollen)a
  @fields [:place_id, :observed_at, :provider, :fetched_at, :raw_weather, :raw_air] ++
            @weather_fields ++ @air_fields ++ @pollen_fields
  @non_negative_fields ~w(precipitation rain snowfall weather_code cloud_cover wind_speed_10m wind_gusts_10m sunshine_duration shortwave_radiation european_aqi pm10 pm2_5 carbon_monoxide nitrogen_dioxide sulphur_dioxide ozone aerosol_optical_depth dust uv_index alder_pollen birch_pollen grass_pollen mugwort_pollen olive_pollen ragweed_pollen)a

  schema "environment_hours" do
    field :place_id, :integer
    field :observed_at, :integer
    field :provider, :string
    field :temperature_2m, :float
    field :apparent_temperature, :float
    field :relative_humidity_2m, :float
    field :precipitation, :float
    field :rain, :float
    field :snowfall, :float
    field :weather_code, :integer
    field :cloud_cover, :float
    field :wind_speed_10m, :float
    field :wind_gusts_10m, :float
    field :is_day, :boolean
    field :sunshine_duration, :float
    field :shortwave_radiation, :float
    field :european_aqi, :float
    field :pm10, :float
    field :pm2_5, :float
    field :carbon_monoxide, :float
    field :nitrogen_dioxide, :float
    field :sulphur_dioxide, :float
    field :ozone, :float
    field :aerosol_optical_depth, :float
    field :dust, :float
    field :uv_index, :float
    field :alder_pollen, :float
    field :birch_pollen, :float
    field :grass_pollen, :float
    field :mugwort_pollen, :float
    field :olive_pollen, :float
    field :ragweed_pollen, :float
    field :fetched_at, :integer
    field :raw_weather, :map
    field :raw_air, :map
  end

  def changeset(environment_hour, attrs) do
    environment_hour
    |> cast(attrs, @fields)
    |> validate_required([:place_id, :observed_at, :provider, :fetched_at])
    |> validate_number(:place_id, greater_than: 0)
    |> validate_number(:fetched_at, greater_than_or_equal_to: 0)
    |> validate_number(:temperature_2m, greater_than_or_equal_to: -100, less_than_or_equal_to: 70)
    |> validate_number(:apparent_temperature,
      greater_than_or_equal_to: -120,
      less_than_or_equal_to: 80
    )
    |> validate_number(:relative_humidity_2m,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100
    )
    |> validate_number(:cloud_cover, greater_than_or_equal_to: 0, less_than_or_equal_to: 100)
    |> validate_number(:sunshine_duration,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 3600
    )
    |> validate_non_negative(@non_negative_fields)
    |> validate_aligned_hour(:observed_at)
    |> unique_constraint(:provider,
      name: "environment_hours_place_id_observed_at_provider_index"
    )
  end

  def fields, do: @fields

  defp validate_non_negative(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, acc ->
      validate_number(acc, field, greater_than_or_equal_to: 0)
    end)
  end

  defp validate_aligned_hour(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      if is_integer(value) and rem(value, 3600) == 0,
        do: [],
        else: [{field, "must be an aligned UTC epoch-second hour"}]
    end)
  end
end
