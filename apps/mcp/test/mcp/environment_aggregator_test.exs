defmodule Mcp.EnvironmentAggregatorTest do
  use ExUnit.Case, async: true

  alias Mcp.Environment.Aggregator

  test "aggregates only the observations for the assigned place and preserves missing pollen" do
    berlin = %{
      id: 1,
      canonical_label: "Berlin, Germany",
      country_code: "DE",
      timezone: "Europe/Berlin"
    }

    vienna = %{
      id: 2,
      canonical_label: "Vienna, Austria",
      country_code: "AT",
      timezone: "Europe/Vienna"
    }

    start = DateTime.from_iso8601("2026-06-14T22:00:00Z") |> elem(1) |> DateTime.to_unix()

    locations =
      for index <- 0..23 do
        %{
          hour_at: start + index * 3_600,
          place_id: if(index < 8, do: 1, else: 2),
          source: if(index == 8, do: "calendar", else: "carry_forward"),
          confidence: "high",
          reason: "Berlin → Vienna",
          manual: false
        }
      end

    observations =
      Enum.flat_map(locations, fn location ->
        assigned = %{
          place_id: location.place_id,
          observed_at: location.hour_at,
          provider: "open_meteo",
          temperature_2m: if(location.place_id == 1, do: 10.0, else: 20.0),
          apparent_temperature: if(location.place_id == 1, do: 9.0, else: 21.0),
          precipitation: 0.5,
          sunshine_duration: if(location.place_id == 2, do: 1_800, else: 0),
          is_day: location.hour_at < start + 12 * 3_600,
          european_aqi: 40,
          pm2_5: 5,
          pm10: 10,
          nitrogen_dioxide: 12,
          ozone: 50,
          grass_pollen: nil,
          fetched_at: location.hour_at * 1_000
        }

        # A same-hour observation for the wrong city must not leak into the day.
        wrong = %{
          assigned
          | place_id: if(location.place_id == 1, do: 2, else: 1),
            temperature_2m: 99.0
        }

        [assigned, wrong]
      end)

    assert {:ok, attrs} =
             Aggregator.build(~D[2026-06-15], locations, observations, [berlin, vienna],
               timezone: "Europe/Berlin"
             )

    assert attrs.primary_place_id == 2
    assert attrs.location_hours == 24
    assert attrs.weather_hours == 24
    assert attrs.temperature_min_c == 10.0
    assert attrs.temperature_mean_c == 16.67
    assert attrs.temperature_max_c == 20.0
    assert attrs.sunshine_hours == 8.0
    assert attrs.daylight_hours == 12.0
    assert attrs.precipitation_sum_mm == 12.0
    assert attrs.grass_pollen_max_grains_m3 == nil
    assert attrs.pollen_hours == 0
    assert attrs.missing == ["pollen"]

    assert [first, second, third] = attrs.locations
    assert first["label"] == "Berlin, Germany"
    assert first["hours"] == 8
    assert second["label"] == "Vienna, Austria"
    assert second["source"] == "calendar"
    assert second["hours"] == 1
    assert third["hours"] == 15
  end

  test "returns empty without a location assignment" do
    assert :empty = Aggregator.build(~D[2026-06-15], [], [], [])
  end

  test "retains explicit provider-stale markers even when cached values cover the day" do
    start = DateTime.from_iso8601("2026-06-14T22:00:00Z") |> elem(1) |> DateTime.to_unix()

    locations =
      for index <- 0..23,
          do: %{hour_at: start + index * 3_600, place_id: 1, source: "home", confidence: "high"}

    observations =
      Enum.map(locations, fn location ->
        %{
          place_id: 1,
          observed_at: location.hour_at,
          provider: "open_meteo",
          temperature_2m: 20.0,
          european_aqi: 30.0,
          grass_pollen: 2.0,
          fetched_at: location.hour_at * 1_000
        }
      end)

    assert {:ok, attrs} =
             Aggregator.build(~D[2026-06-15], locations, observations, [%{id: 1}],
               timezone: "Europe/Berlin",
               forced_missing: ["air_quality_stale", "pollen_stale"]
             )

    assert attrs.air_quality_hours == 24
    assert attrs.pollen_hours == 24
    assert attrs.missing == ["air_quality_stale", "pollen_stale"]
  end

  test "uses the real 23-hour DST day for location coverage" do
    start = DateTime.new!(~D[2026-03-29], ~T[00:00:00], "Europe/Berlin") |> DateTime.to_unix()

    locations =
      for index <- 0..22,
          do: %{hour_at: start + index * 3_600, place_id: 1, source: "home", confidence: "high"}

    assert {:ok, attrs} =
             Aggregator.build(~D[2026-03-29], locations, [], [%{id: 1}],
               timezone: "Europe/Berlin"
             )

    refute "location" in attrs.missing
  end
end
