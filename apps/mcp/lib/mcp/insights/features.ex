defmodule Mcp.Insights.Features do
  @moduledoc """
  Bulk daily feature matrix for cross-context pattern discovery.

  The matrix is intentionally provenance-rich and null-tolerant: only observed
  values are present for a day, and absence means missing data rather than zero.
  Legacy biometric rows with an invalid source identifier fail the biometric
  slice closed and the untrusted identifier is never copied into the matrix.
  """

  @max_window_days 366
  @version 1

  @definitions [
    {"food.kcal", "food", "continuous", ["factor"], "Calories", "kcal", "calendar_day", [0, 1]},
    {"food.caffeine_mg", "food", "continuous", ["factor"], "Caffeine", "mg", "calendar_day",
     [0, 1]},
    {"health.active_kcal", "health", "continuous", ["factor"], "Active kcal", "kcal",
     "calendar_day", [0, 1]},
    {"body.weight_kg", "body", "continuous", ["factor", "outcome"], "Weight", "kg",
     "calendar_day", [0]},
    {"biometric.sleep_minutes", "health", "continuous", ["outcome"], "Sleep duration", "minutes",
     "wake_day", [0, 1]},
    {"biometric.sleep_efficiency", "health", "continuous", ["outcome"], "Sleep efficiency",
     "percent", "wake_day", [0, 1]},
    {"biometric.hrv_rmssd_ms", "health", "continuous", ["outcome"], "HRV", "ms", "wake_day",
     [0, 1]},
    {"biometric.rhr_bpm", "health", "continuous", ["outcome"], "Resting heart rate", "bpm",
     "wake_day", [0, 1]},
    {"biometric.recovery_score", "health", "continuous", ["outcome"], "Recovery", "score",
     "wake_day", [0, 1]},
    {"biometric.strain", "health", "continuous", ["factor", "outcome"], "Strain", "score",
     "wake_day", [0, 1]},
    {"mood.valence_avg", "mood", "continuous", ["outcome"], "Valence", "rating", "calendar_day",
     [0, 1]},
    {"mood.arousal_avg", "mood", "continuous", ["outcome"], "Arousal", "rating", "calendar_day",
     [0, 1]},
    {"mood.stress_avg", "mood", "continuous", ["outcome"], "Stress", "rating", "calendar_day",
     [0, 1]},
    {"mood.energy_avg", "mood", "continuous", ["outcome"], "Energy", "rating", "calendar_day",
     [0, 1]},
    {"mood.confirmed_entry_count", "mood", "continuous", ["coverage"], "Mood entries", "count",
     "calendar_day", [0]},
    {"symptom.accepted_observation_count", "health", "continuous", ["outcome"],
     "Symptom observations", "count", "calendar_day", [0, 1]},
    {"symptom.accepted_present_count", "health", "continuous", ["outcome"], "Present symptoms",
     "count", "calendar_day", [0, 1]},
    {"symptom.accepted_symptom_count", "health", "continuous", ["outcome"], "Symptom types",
     "count", "calendar_day", [0, 1]},
    {"symptom.severity_avg", "health", "continuous", ["outcome"], "Symptom severity average",
     "rating", "calendar_day", [0, 1]},
    {"symptom.severity_max", "health", "continuous", ["outcome"], "Symptom severity max",
     "rating", "calendar_day", [0, 1]},
    {"music.scrobbles", "music", "continuous", ["factor"], "Scrobbles", "count", "calendar_day",
     [0, 1]},
    {"music.unique_artists", "music", "continuous", ["factor"], "Unique artists", "count",
     "calendar_day", [0, 1]},
    {"music.unique_tracks", "music", "continuous", ["factor"], "Unique tracks", "count",
     "calendar_day", [0, 1]},
    {"weather.sunshine_hours", "environment", "continuous", ["factor"], "Sunshine", "hours",
     "calendar_day", [0, 1]},
    {"weather.daylight_hours", "environment", "continuous", ["factor"], "Daylight", "hours",
     "calendar_day", [0, 1]},
    {"weather.temperature_mean_c", "environment", "continuous", ["factor"], "Mean temperature",
     "celsius", "calendar_day", [0, 1]},
    {"weather.temperature_max_c", "environment", "continuous", ["factor"], "Max temperature",
     "celsius", "calendar_day", [0, 1]},
    {"weather.precipitation_sum_mm", "environment", "continuous", ["factor"], "Precipitation",
     "mm", "calendar_day", [0, 1]},
    {"weather.european_aqi_mean", "environment", "continuous", ["factor"], "European AQI",
     "index", "calendar_day", [0, 1]},
    {"weather.pm2_5_mean_ug_m3", "environment", "continuous", ["factor"], "PM2.5", "ug_m3",
     "calendar_day", [0, 1]},
    {"weather.grass_pollen_max_grains_m3", "environment", "continuous", ["factor"],
     "Grass pollen", "grains_m3", "calendar_day", [0, 1]},
    {"location.location_hours", "environment", "continuous", ["coverage"], "Location coverage",
     "hours", "calendar_day", [0]},
    {"location.home_hours", "environment", "continuous", ["factor"], "Home hours", "hours",
     "calendar_day", [0, 1]},
    {"location.travel_day", "environment", "binary", ["factor"], "Travel day", "flag",
     "calendar_day", [0, 1]},
    {"location.place_count", "environment", "continuous", ["factor"], "Distinct places", "count",
     "calendar_day", [0, 1]}
  ]

  @doc """
  Return `%{"days", "definitions", "sources_skipped"}` for an inclusive date range.
  """
  def build(%Date{} = from, %Date{} = to, opts \\ []) do
    cond do
      Date.compare(from, to) == :gt ->
        {:error, "from must be <= to"}

      Date.diff(to, from) + 1 > @max_window_days ->
        {:error, "window too large: max #{@max_window_days} days per call"}

      true ->
        from_iso = Date.to_iso8601(from)
        to_iso = Date.to_iso8601(to)

        {features, skipped} =
          %{}
          |> merge_source("food", fn -> food_features(from_iso, to_iso) end)
          |> merge_source("activity", fn -> activity_features(from_iso, to_iso) end)
          |> merge_source("body", fn -> body_features(from_iso, to_iso) end)
          |> merge_source("biometrics", fn -> biometric_features(from_iso, to_iso, opts) end)
          |> merge_source("mood", fn -> mood_features(from_iso, to_iso) end)
          |> merge_source("symptoms", fn -> symptom_features(from_iso, to_iso) end)
          |> merge_source("music", fn -> music_features(from_iso, to_iso) end)
          |> merge_source("environment", fn -> environment_features(from_iso, to_iso) end)

        visible_features = strip_control_days(features)

        days =
          Date.range(from, to)
          |> Enum.map(&Date.to_iso8601/1)
          |> Enum.map(fn date ->
            %{
              "date" => date,
              "features" => Map.get(visible_features, date, %{})
            }
          end)

        {:ok,
         %{
           "version" => @version,
           "from" => from_iso,
           "to" => to_iso,
           "days" => days,
           "definitions" => definitions(),
           "sources_skipped" => Enum.reverse(skipped),
           "truncated" => truncated(features),
           "coverage" => coverage(days, definitions())
         }}
    end
  end

  def daily_matrix(%Date{} = from, %Date{} = to, opts \\ []), do: build(from, to, opts)

  def definitions do
    Enum.map(@definitions, fn {id, domain, kind, roles, label, unit, alignment, allowed_lags} ->
      %{
        "id" => id,
        "domain" => domain,
        "kind" => kind,
        "roles" => roles,
        "label" => label,
        "unit" => unit,
        "alignment" => alignment,
        "allowed_lags" => allowed_lags,
        "missing" => "absent"
      }
    end)
  end

  defp merge_source({acc, skipped}, name, fun) do
    values = fun.()
    {merge_days(acc, values), skipped}
  rescue
    error -> {acc, [%{"source" => name, "reason" => Exception.message(error)} | skipped]}
  catch
    :exit, reason -> {acc, [%{"source" => name, "reason" => inspect(reason)} | skipped]}
  end

  defp merge_source(acc, name, fun), do: merge_source({acc, []}, name, fun)

  defp merge_days(left, right) do
    Map.merge(left, right, fn
      "__truncated__", a, b -> MapSet.union(a, b)
      _date, a, b -> Map.merge(a, b)
    end)
  end

  defp strip_control_days(features), do: Map.delete(features, "__truncated__")

  defp truncated(features) do
    features
    |> Map.get("__truncated__", MapSet.new())
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp feature(id, value, source, coverage) when is_number(value) do
    definition = Map.fetch!(definitions_by_id(), id)

    %{
      "value" => value,
      "source" => source,
      "alignment" => definition["alignment"],
      "coverage" => coverage
    }
  end

  defp definitions_by_id, do: Map.new(definitions(), &{&1["id"], &1})

  defp coverage(days, definitions) do
    total = length(days)

    Map.new(definitions, fn definition ->
      id = definition["id"]
      observed = Enum.count(days, &Map.has_key?(&1["features"], id))

      {id,
       %{
         "observed_days" => observed,
         "missing_days" => total - observed,
         "coverage_ratio" => ratio(observed, total)
       }}
    end)
  end

  defp ratio(_observed, 0), do: nil
  defp ratio(observed, total), do: Float.round(observed / total, 3)

  defp put_number(acc, id, value, source, coverage \\ %{})
  defp put_number(acc, _id, value, _source, _coverage) when not is_number(value), do: acc

  defp put_number(acc, id, value, source, coverage) do
    Map.put(acc, id, feature(id, value * 1.0, source, coverage))
  end

  defp food_features(from, to) do
    Mcp.Food.daily_totals(from, to)
    |> Map.new(fn row ->
      features =
        %{}
        |> put_number("food.kcal", row["kcal"], "food.daily_totals", %{
          "entry_count" => row["entries"]
        })
        |> put_number("food.caffeine_mg", row["caffeine_mg"], "food.daily_totals", %{
          "entry_count" => row["entries"]
        })

      {row["date"], features}
    end)
  end

  defp activity_features(from, to) do
    cap = source_cap()
    rows = Mcp.Health.get_activity_events(%{"from" => from, "to" => to, "limit" => cap})

    rows
    |> Enum.group_by(& &1["local_date"])
    |> Map.new(fn {date, day_rows} ->
      kcal_values = day_rows |> Enum.map(& &1["active_kcal"]) |> Enum.filter(&is_number/1)
      kcal = if kcal_values == [], do: nil, else: Enum.sum(kcal_values)

      {date,
       %{}
       |> put_number("health.active_kcal", kcal, "health.activity_events", %{
         "event_count" => length(day_rows)
       })}
    end)
    |> mark_truncated(rows, cap, "activity")
  end

  defp source_cap, do: min(Application.get_env(:mcp, :insights_source_cap, 1000), 1000)

  defp mark_truncated(by_day, rows, cap, source) do
    if length(rows) == cap do
      Map.update(by_day, "__truncated__", MapSet.new([source]), &MapSet.put(&1, source))
    else
      by_day
    end
  end

  defp body_features(from, to) do
    %{"series" => series} = Mcp.Body.weight_series(%{"from" => from, "to" => to, "limit" => 366})

    series
    |> Enum.filter(&is_number(&1["weight_kg"]))
    |> Map.new(fn row ->
      {row["local_date"],
       put_number(%{}, "body.weight_kg", row["weight_kg"], "body.weight_series")}
    end)
  end

  defp biometric_features(from, to, opts) do
    pin = Keyword.get(opts, :source)
    cap = source_cap()
    rows = Mcp.Health.get_biometric_daily(%{"from" => from, "to" => to, "limit" => cap})
    validate_biometric_sources!(rows)
    by_metric_source = biometric_source_selection(rows, pin)

    rows
    |> Enum.group_by(& &1["local_date"])
    |> Map.new(fn {date, day_rows} ->
      features =
        Enum.reduce(day_rows, %{}, fn row, acc ->
          Enum.reduce(biometric_metrics(), acc, fn {field, id}, inner ->
            if row["source"] == Map.get(by_metric_source, field) do
              put_number(inner, id, row[field], "health.biometric_daily:#{row["source"]}", %{
                "source" => row["source"]
              })
            else
              inner
            end
          end)
        end)

      {date, features}
    end)
    |> Enum.reject(fn {_date, features} -> map_size(features) == 0 end)
    |> Map.new()
    |> mark_truncated(rows, cap, "biometrics")
  end

  defp validate_biometric_sources!(rows) do
    if Enum.any?(rows, &(not Mcp.Health.valid_biometric_source?(&1["source"]))) do
      raise ArgumentError, "invalid biometric source identifier"
    end

    :ok
  end

  defp biometric_source_selection(rows, pin) do
    Map.new(biometric_metrics(), fn {field, _id} ->
      counts =
        rows
        |> Enum.filter(&is_number(&1[field]))
        |> Enum.frequencies_by(& &1["source"])

      used =
        if is_binary(pin) do
          if Map.has_key?(counts, pin), do: pin
        else
          counts
          |> Enum.sort_by(fn {source, count} -> {-count, source} end)
          |> List.first()
          |> case do
            nil -> nil
            {source, _count} -> source
          end
        end

      {field, used}
    end)
  end

  defp biometric_metrics do
    [
      {"sleep_minutes", "biometric.sleep_minutes"},
      {"sleep_efficiency", "biometric.sleep_efficiency"},
      {"hrv_rmssd_ms", "biometric.hrv_rmssd_ms"},
      {"rhr_bpm", "biometric.rhr_bpm"},
      {"recovery_score", "biometric.recovery_score"},
      {"strain", "biometric.strain"}
    ]
  end

  defp mood_features(from, to) do
    Mcp.Mood.daily_features(from, to)
    |> Map.new(fn row ->
      features =
        %{}
        |> put_number(
          "mood.confirmed_entry_count",
          row["confirmed_entry_count"],
          "mood.daily_features"
        )
        |> put_mood_metric("mood.valence_avg", row["valence"])
        |> put_mood_metric("mood.arousal_avg", row["arousal"])
        |> put_mood_metric("mood.stress_avg", row["stress"])
        |> put_mood_metric("mood.energy_avg", row["energy"])

      {row["date"], features}
    end)
  end

  defp put_mood_metric(acc, id, %{"avg" => avg, "count" => count}) do
    put_number(acc, id, avg, "mood.daily_features", %{"entry_count" => count})
  end

  defp put_mood_metric(acc, _id, _metric), do: acc

  defp symptom_features(from, to) do
    Mcp.Health.Symptoms.daily_features(from, to)
    |> Map.new(fn row ->
      features =
        %{}
        |> put_number(
          "symptom.accepted_observation_count",
          row["accepted_observation_count"],
          "health.symptom_observations"
        )
        |> put_number(
          "symptom.accepted_present_count",
          row["accepted_present_count"],
          "health.symptom_observations"
        )
        |> put_number(
          "symptom.accepted_symptom_count",
          row["accepted_symptom_count"],
          "health.symptom_observations"
        )
        |> put_number("symptom.severity_avg", row["severity_avg"], "health.symptom_observations")
        |> put_number("symptom.severity_max", row["severity_max"], "health.symptom_observations")

      {row["date"], features}
    end)
  end

  defp music_features(from, to) do
    case Mcp.Music.daily_summaries(from, to) do
      {:ok, rows} ->
        Map.new(rows, fn row ->
          date = row.date

          features =
            %{}
            |> put_number("music.scrobbles", row.scrobbles, "music.daily_summaries")
            |> put_number("music.unique_artists", row.unique_artists, "music.daily_summaries")
            |> put_number("music.unique_tracks", row.unique_tracks, "music.daily_summaries")

          {date, features}
        end)

      {:error, reason} ->
        raise "music daily summaries unavailable: #{inspect(reason)}"
    end
  end

  defp environment_features(from, to) do
    home = Mcp.Environment.home_place()

    Mcp.Environment.list_environment_days(from, to)
    |> Map.new(fn row ->
      location_stats = location_stats(row.locations || [], home)

      features =
        %{}
        |> put_number(
          "weather.sunshine_hours",
          row.sunshine_hours,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.daylight_hours",
          row.daylight_hours,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.temperature_mean_c",
          row.temperature_mean_c,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.temperature_max_c",
          row.temperature_max_c,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.precipitation_sum_mm",
          row.precipitation_sum_mm,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.european_aqi_mean",
          row.european_aqi_mean,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.pm2_5_mean_ug_m3",
          row.pm2_5_mean_ug_m3,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "weather.grass_pollen_max_grains_m3",
          row.grass_pollen_max_grains_m3,
          "environment.environment_days",
          env_coverage(row)
        )
        |> put_number(
          "location.location_hours",
          row.location_hours,
          "environment.environment_days",
          %{
            "location_hours" => row.location_hours
          }
        )
        |> put_number(
          "location.home_hours",
          location_stats.home_hours,
          "environment.environment_days",
          %{
            "location_hours" => row.location_hours,
            "home_resolved" => location_stats.home_resolved?
          }
        )
        |> put_number(
          "location.travel_day",
          binary_value(location_stats.travel_day?),
          "environment.environment_days",
          %{
            "location_hours" => row.location_hours,
            "home_resolved" => location_stats.home_resolved?
          }
        )
        |> put_number(
          "location.place_count",
          location_stats.place_count,
          "environment.environment_days",
          %{
            "location_hours" => row.location_hours
          }
        )

      {row.local_date, features}
    end)
  end

  defp env_coverage(row) do
    %{
      "weather_hours" => row.weather_hours,
      "air_quality_hours" => row.air_quality_hours,
      "pollen_hours" => row.pollen_hours,
      "missing" => row.missing || []
    }
  end

  defp location_stats(locations, home) do
    home_id = if home, do: home.id

    place_ids =
      locations
      |> Enum.map(&location_place_id/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    home_hours =
      if home_id && place_ids != [] do
        locations
        |> Enum.filter(&(location_place_id(&1) == home_id))
        |> Enum.map(&location_hours/1)
        |> Enum.sum()
        |> then(&(&1 * 1.0))
      end

    away_from_home? = home_id && Enum.any?(place_ids, &(&1 != home_id))

    travel_day? =
      cond do
        place_ids == [] -> nil
        length(place_ids) > 1 -> true
        away_from_home? -> true
        is_nil(home_id) -> nil
        true -> false
      end

    %{
      home_hours: home_hours,
      home_resolved?: not is_nil(home_id),
      place_count: if(place_ids == [], do: nil, else: length(place_ids)),
      travel_day?: travel_day?
    }
  end

  defp binary_value(true), do: 1
  defp binary_value(false), do: 0
  defp binary_value(nil), do: nil

  defp location_place_id(%{"place_id" => id}) when is_integer(id), do: id
  defp location_place_id(%{place_id: id}) when is_integer(id), do: id
  defp location_place_id(_location), do: nil

  defp location_hours(%{"hours" => hours}) when is_number(hours), do: hours
  defp location_hours(%{hours: hours}) when is_number(hours), do: hours
  defp location_hours(_location), do: 0
end
