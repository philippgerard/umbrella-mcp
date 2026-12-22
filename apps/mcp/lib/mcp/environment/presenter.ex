defmodule Mcp.Environment.Presenter do
  @moduledoc """
  Compact JSON presentation for persisted environment-day records.

  This module deliberately reads only the Environment SQLite repository. It
  never geocodes and never calls a weather provider, so the read tools remain
  fast and deterministic even when Open-Meteo or CalDAV is unavailable.
  """

  alias Mcp.Environment
  alias Mcp.Environment.EnvironmentDay

  @doc "Return one presented day, or nil when no aggregate has been persisted."
  def day(%Date{} = date) do
    date
    |> Environment.get_environment_day()
    |> present()
  end

  def day(date) when is_binary(date) do
    case Date.from_iso8601(date) do
      {:ok, parsed} -> day(parsed)
      _ -> nil
    end
  end

  @doc "Return presented persisted days in an inclusive date range, oldest first."
  def range(%Date{} = from, %Date{} = to) do
    from
    |> Environment.list_environment_days(to)
    |> Enum.map(&present/1)
  end

  @doc "Present one persisted aggregate as compact nested JSON."
  def present(nil), do: nil

  def present(%EnvironmentDay{} = row) do
    primary = Environment.get_place(row.primary_place_id)

    compact(%{
      "date" => row.local_date,
      "location" => %{
        "primary" => place(primary),
        "segments" => row.locations || []
      },
      "weather" => %{
        "sunshine_hours" => row.sunshine_hours,
        "daylight_hours" => row.daylight_hours,
        "temperature_c" =>
          extrema(row.temperature_min_c, row.temperature_mean_c, row.temperature_max_c),
        "apparent_temperature_c" =>
          extrema(
            row.apparent_temperature_min_c,
            row.apparent_temperature_mean_c,
            row.apparent_temperature_max_c
          ),
        "precipitation_mm" => row.precipitation_sum_mm
      },
      "air_quality" => %{
        "european_aqi" => mean_max(row.european_aqi_mean, row.european_aqi_max),
        "pm2_5_ug_m3" => mean_max(row.pm2_5_mean_ug_m3, row.pm2_5_max_ug_m3),
        "pm10_ug_m3" => mean_max(row.pm10_mean_ug_m3, row.pm10_max_ug_m3),
        "nitrogen_dioxide_ug_m3" =>
          mean_max(row.nitrogen_dioxide_mean_ug_m3, row.nitrogen_dioxide_max_ug_m3),
        "ozone_ug_m3" => mean_max(row.ozone_mean_ug_m3, row.ozone_max_ug_m3)
      },
      "pollen" => %{
        "alder_max_grains_m3" => row.alder_pollen_max_grains_m3,
        "birch_max_grains_m3" => row.birch_pollen_max_grains_m3,
        "grass_max_grains_m3" => row.grass_pollen_max_grains_m3,
        "mugwort_max_grains_m3" => row.mugwort_pollen_max_grains_m3,
        "olive_max_grains_m3" => row.olive_pollen_max_grains_m3,
        "ragweed_max_grains_m3" => row.ragweed_pollen_max_grains_m3
      },
      "coverage" => %{
        "location_hours" => row.location_hours,
        "weather_hours" => row.weather_hours,
        "air_quality_hours" => row.air_quality_hours,
        "pollen_hours" => row.pollen_hours
      },
      "missing" => row.missing || [],
      "modeled" => row.modeled,
      "provider" => row.provider,
      "attribution" => row.attribution,
      "updated_at" => iso_milliseconds(row.updated_at)
    })
  end

  defp place(nil), do: nil

  defp place(row) do
    compact(%{
      "id" => row.id,
      "label" => row.canonical_label,
      "country_code" => row.country_code,
      "latitude" => row.latitude,
      "longitude" => row.longitude,
      "timezone" => row.timezone,
      "home" => row.home
    })
  end

  defp extrema(min, mean, max), do: compact(%{"min" => min, "mean" => mean, "max" => max})
  defp mean_max(mean, max), do: compact(%{"mean" => mean, "max" => max})

  defp iso_milliseconds(value) when is_integer(value) do
    case DateTime.from_unix(value, :millisecond) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      _ -> nil
    end
  end

  defp iso_milliseconds(_value), do: nil

  # JSON compaction is recursive. Only nil disappears: false, zero, empty
  # coverage maps, and an explicit empty missing list all carry meaning.
  defp compact(map) when is_map(map) do
    map
    |> Enum.reduce(%{}, fn
      {_key, nil}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, compact(value))
    end)
  end

  defp compact(list) when is_list(list), do: Enum.map(list, &compact/1)
  defp compact(value), do: value
end
