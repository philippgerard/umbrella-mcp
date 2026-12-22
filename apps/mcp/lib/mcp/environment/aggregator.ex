defmodule Mcp.Environment.Aggregator do
  @moduledoc """
  Builds one persisted environment-day row from hourly location assignments and
  provider observations. The aggregation follows the umbrella's `LOCAL_TZ` day
  boundary; provider hours remain UTC and are joined by `{place_id, hour}`.

  Missing observations stay missing. In particular, a day with no pollen model
  values is not rewritten as zero exposure.
  """

  alias Mcp.Environment.OpenMeteo

  @weather_fields ~w(temperature_2m apparent_temperature precipitation cloud_cover sunshine_duration)a
  @air_fields ~w(european_aqi pm2_5 pm10 nitrogen_dioxide ozone)a
  @pollen_fields ~w(alder_pollen birch_pollen grass_pollen mugwort_pollen olive_pollen ragweed_pollen)a

  @doc "Return `{:ok, attrs}` for a day with location data, otherwise `:empty`."
  def build(%Date{} = date, location_hours, environment_hours, places, opts \\ []) do
    tz = Keyword.get(opts, :timezone, Application.get_env(:mcp, :local_tz, "Etc/UTC"))
    provider = Keyword.get(opts, :provider, OpenMeteo.provider())
    forced_missing = Keyword.get(opts, :forced_missing, [])
    stale_by_place = Keyword.get(opts, :stale_by_place, %{})

    locations =
      location_hours
      |> Enum.map(&plain/1)
      |> Enum.filter(&(local_date(&1, tz) == date))
      |> Enum.sort_by(&field(&1, :hour_at))

    if locations == [] do
      :empty
    else
      forced_missing =
        locations
        |> Enum.flat_map(&Map.get(stale_by_place, field(&1, :place_id), []))
        |> Kernel.++(forced_missing)
        |> Enum.uniq()

      place_map = Map.new(places, fn place -> {field(place, :id), plain(place)} end)

      observations =
        environment_hours
        |> Enum.map(&plain/1)
        |> Enum.filter(&(field(&1, :provider) == provider))
        |> Enum.group_by(&{field(&1, :place_id), field(&1, :observed_at)})
        |> Map.new(fn {key, rows} -> {key, Enum.max_by(rows, &field(&1, :fetched_at, 0))} end)

      joined =
        Enum.map(locations, fn location ->
          observation = observations[{field(location, :place_id), field(location, :hour_at)}]
          {location, observation}
        end)

      weather_rows = present_rows(joined, @weather_fields)
      air_rows = present_rows(joined, @air_fields)
      pollen_rows = present_rows(joined, @pollen_fields)
      expected = expected_hours(date, tz)
      location_count = length(locations)
      weather_count = length(weather_rows)
      air_count = length(air_rows)
      pollen_count = length(pollen_rows)

      attrs = %{
        local_date: Date.to_iso8601(date),
        primary_place_id: primary_place_id(locations),
        locations: location_segments(locations, place_map),
        sunshine_hours: sum(joined, :sunshine_duration, 3_600),
        daylight_hours: count_true(joined, :is_day),
        temperature_min_c: minimum(joined, :temperature_2m),
        temperature_mean_c: mean(joined, :temperature_2m),
        temperature_max_c: maximum(joined, :temperature_2m),
        apparent_temperature_min_c: minimum(joined, :apparent_temperature),
        apparent_temperature_mean_c: mean(joined, :apparent_temperature),
        apparent_temperature_max_c: maximum(joined, :apparent_temperature),
        precipitation_sum_mm: sum(joined, :precipitation),
        european_aqi_mean: mean(joined, :european_aqi),
        european_aqi_max: maximum(joined, :european_aqi),
        pm2_5_mean_ug_m3: mean(joined, :pm2_5),
        pm2_5_max_ug_m3: maximum(joined, :pm2_5),
        pm10_mean_ug_m3: mean(joined, :pm10),
        pm10_max_ug_m3: maximum(joined, :pm10),
        nitrogen_dioxide_mean_ug_m3: mean(joined, :nitrogen_dioxide),
        nitrogen_dioxide_max_ug_m3: maximum(joined, :nitrogen_dioxide),
        ozone_mean_ug_m3: mean(joined, :ozone),
        ozone_max_ug_m3: maximum(joined, :ozone),
        alder_pollen_max_grains_m3: maximum(joined, :alder_pollen),
        birch_pollen_max_grains_m3: maximum(joined, :birch_pollen),
        grass_pollen_max_grains_m3: maximum(joined, :grass_pollen),
        mugwort_pollen_max_grains_m3: maximum(joined, :mugwort_pollen),
        olive_pollen_max_grains_m3: maximum(joined, :olive_pollen),
        ragweed_pollen_max_grains_m3: maximum(joined, :ragweed_pollen),
        location_hours: location_count,
        weather_hours: weather_count,
        air_quality_hours: air_count,
        pollen_hours: pollen_count,
        missing:
          expected
          |> missing(location_count, weather_count, air_count, pollen_count)
          |> Kernel.++(forced_missing)
          |> Enum.uniq(),
        provider: provider,
        attribution: OpenMeteo.attribution(),
        modeled: true
      }

      {:ok, attrs}
    end
  end

  defp present_rows(joined, fields) do
    Enum.filter(joined, fn {_location, observation} ->
      observation != nil and Enum.any?(fields, &(number(field(observation, &1)) != nil))
    end)
  end

  defp local_date(location, tz) do
    location
    |> field(:hour_at)
    |> DateTime.from_unix!()
    |> DateTime.shift_zone!(tz)
    |> DateTime.to_date()
  end

  defp expected_hours(date, tz) do
    start_at = DateTime.new!(date, ~T[00:00:00], tz) |> DateTime.shift_zone!("Etc/UTC")

    end_at =
      DateTime.new!(Date.add(date, 1), ~T[00:00:00], tz)
      |> DateTime.shift_zone!("Etc/UTC")

    DateTime.diff(end_at, start_at, :hour)
  end

  defp primary_place_id(locations) do
    locations
    |> Enum.group_by(&field(&1, :place_id))
    |> Enum.max_by(fn {_place_id, rows} ->
      {length(rows), rows |> List.last() |> field(:hour_at)}
    end)
    |> elem(0)
  end

  defp location_segments(locations, place_map) do
    locations
    |> Enum.reduce([], fn row, segments ->
      case segments do
        [current | rest] ->
          if contiguous?(current, row) do
            [%{current | to: field(row, :hour_at) + 3_600, hours: current.hours + 1} | rest]
          else
            [new_segment(row, place_map) | segments]
          end

        _ ->
          [new_segment(row, place_map) | segments]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn segment ->
      %{
        "place_id" => segment.place_id,
        "label" => segment.label,
        "country_code" => segment.country_code,
        "timezone" => segment.timezone,
        "from" => iso(segment.from),
        "to" => iso(segment.to),
        "hours" => segment.hours,
        "source" => segment.source,
        "confidence" => segment.confidence,
        "reason" => segment.reason,
        "manual" => segment.manual
      }
      |> compact()
    end)
  end

  defp contiguous?(segment, row) do
    segment.to == field(row, :hour_at) and
      segment.place_id == field(row, :place_id) and
      segment.source == field(row, :source) and
      segment.confidence == field(row, :confidence) and
      segment.reason == field(row, :reason) and
      segment.manual == field(row, :manual, false)
  end

  defp new_segment(row, place_map) do
    place_id = field(row, :place_id)
    place = Map.get(place_map, place_id, %{})
    hour = field(row, :hour_at)

    %{
      place_id: place_id,
      label: field(place, :canonical_label),
      country_code: field(place, :country_code),
      timezone: field(place, :timezone),
      from: hour,
      to: hour + 3_600,
      hours: 1,
      source: field(row, :source),
      confidence: field(row, :confidence),
      reason: field(row, :reason),
      manual: field(row, :manual, false)
    }
  end

  defp values(joined, key) do
    joined
    |> Enum.map(fn {_location, observation} ->
      if observation, do: number(field(observation, key)), else: nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp minimum(joined, key) do
    case values(joined, key) do
      [] -> nil
      values -> values |> Enum.min() |> rounded()
    end
  end

  defp maximum(joined, key) do
    case values(joined, key) do
      [] -> nil
      values -> values |> Enum.max() |> rounded()
    end
  end

  defp mean(joined, key) do
    case values(joined, key) do
      [] -> nil
      values -> values |> then(&(Enum.sum(&1) / length(&1))) |> rounded()
    end
  end

  defp sum(joined, key, divisor \\ 1) do
    case values(joined, key) do
      [] -> nil
      values -> values |> Enum.sum() |> Kernel./(divisor) |> rounded()
    end
  end

  defp count_true(joined, key) do
    values =
      Enum.map(joined, fn {_location, observation} ->
        if observation, do: field(observation, key), else: nil
      end)

    if Enum.any?(values, &is_boolean/1),
      do: Enum.count(values, &(&1 == true)) * 1.0,
      else: nil
  end

  defp missing(expected, locations, weather, air, pollen) do
    []
    |> maybe_missing("location", locations < expected)
    |> maybe_missing("weather", weather < locations)
    |> maybe_missing("air_quality", air < locations)
    |> maybe_missing("pollen", pollen < locations)
    |> Enum.reverse()
  end

  defp maybe_missing(values, _name, false), do: values
  defp maybe_missing(values, name, true), do: [name | values]

  defp plain(%{__struct__: _} = struct), do: Map.from_struct(struct)
  defp plain(map) when is_map(map), do: map

  defp field(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  defp number(value) when is_integer(value), do: value * 1.0
  defp number(value) when is_float(value), do: value
  defp number(_value), do: nil

  defp rounded(value) when is_float(value), do: Float.round(value, 2)
  defp rounded(value), do: value

  defp iso(epoch), do: epoch |> DateTime.from_unix!() |> DateTime.to_iso8601()
  defp compact(map), do: :maps.filter(fn _key, value -> value != nil end, map)
end
