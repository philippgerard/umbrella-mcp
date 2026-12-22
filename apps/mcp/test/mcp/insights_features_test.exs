defmodule Mcp.InsightsFeaturesTest do
  use ExUnit.Case, async: false

  alias Mcp.Insights.Features

  setup do
    repos = [
      Mcp.Repos.Health,
      Mcp.Repos.Food,
      Mcp.Repos.Mood,
      Mcp.Repos.Music,
      Mcp.Repos.Environment
    ]

    owners = Enum.map(repos, &Ecto.Adapters.SQL.Sandbox.start_owner!(&1, shared: true))

    prev_key = Application.get_env(:mcp, :openrouter_api_key)
    prev_cap = Application.get_env(:mcp, :insights_source_cap)
    Application.delete_env(:mcp, :openrouter_api_key)

    on_exit(fn ->
      if prev_key, do: Application.put_env(:mcp, :openrouter_api_key, prev_key)
      restore_env(:insights_source_cap, prev_cap)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "build returns a provenance-rich daily matrix across domains without zero-filling" do
    seed_food("2026-06-01", 1800.0, 120.0)
    seed_activity("2026-06-01", 300)
    seed_weight("2026-06-01", 82.5)
    seed_bio("2026-06-02", %{"sleep_minutes" => 430, "hrv_rmssd_ms" => 55})
    seed_mood("2026-06-01", %{valence: 7, stress: 3})
    seed_symptom("2026-06-01", "Headache", 4)
    seed_music("2026-06-01")
    seed_environment("2026-06-01")

    assert {:ok, result} =
             Features.build(~D[2026-06-01], ~D[2026-06-03])

    assert result["version"] == 1
    assert result["sources_skipped"] == []
    assert is_list(result["definitions"])

    definitions = Map.new(result["definitions"], &{&1["id"], &1})
    assert definitions["food.caffeine_mg"]["roles"] == ["factor"]
    assert definitions["biometric.sleep_minutes"]["alignment"] == "wake_day"
    assert definitions["food.caffeine_mg"]["allowed_lags"] == [0, 1]
    assert definitions["music.scrobbles"]["kind"] == "continuous"

    [d1, d2, d3] = result["days"]
    assert d1["date"] == "2026-06-01"
    assert d1["features"]["food.kcal"]["value"] == 1800.0
    assert d1["features"]["food.kcal"]["source"] == "food.daily_totals"
    assert d1["features"]["health.active_kcal"]["coverage"]["event_count"] == 1
    assert d1["features"]["body.weight_kg"]["value"] == 82.5
    assert d1["features"]["mood.valence_avg"]["value"] == 7.0
    assert d1["features"]["symptom.accepted_present_count"]["value"] == 1.0
    assert d1["features"]["music.scrobbles"]["value"] == 2.0
    assert d1["features"]["weather.temperature_mean_c"]["coverage"]["weather_hours"] == 24
    assert d1["features"]["location.place_count"]["value"] == 1.0
    assert d1["features"]["location.home_hours"]["value"] == 24.0
    assert d1["features"]["location.travel_day"]["value"] == 0.0

    assert d2["features"]["biometric.sleep_minutes"]["value"] == 430.0
    assert d2["features"]["biometric.sleep_minutes"]["source"] == "health.biometric_daily:whoop"

    assert d3 == %{"date" => "2026-06-03", "features" => %{}}
    assert result["coverage"]["food.kcal"]["observed_days"] == 1
    assert result["coverage"]["food.kcal"]["missing_days"] == 2
    assert result["coverage"]["food.kcal"]["coverage_ratio"] == 0.333
    assert result["truncated"] == []
  end

  test "build reports capped activity and biometric sources as truncated" do
    Application.put_env(:mcp, :insights_source_cap, 1)

    seed_activity("2026-06-01", 100)
    seed_activity("2026-06-01", 200, "second")
    seed_bio("2026-06-01", %{"sleep_minutes" => 400})
    seed_bio("2026-06-02", %{"sleep_minutes" => 410})

    assert {:ok, result} = Features.build(~D[2026-06-01], ~D[2026-06-02])
    assert result["truncated"] == ["activity", "biometrics"]
  end

  test "an invalid legacy biometric source fails the slice closed without copying provenance" do
    invalid_source = String.duplicate("x", 65_536)

    Mcp.Repos.Health.query!(
      """
      INSERT INTO biometric_daily (source, source_event_id, local_date, sleep_minutes)
      VALUES (?, 'legacy-invalid-source', '2026-06-01', 420)
      """,
      [invalid_source]
    )

    assert {:ok, result} = Features.build(~D[2026-06-01], ~D[2026-06-01])

    assert %{"source" => "biometrics", "reason" => "invalid biometric source identifier"} in result[
             "sources_skipped"
           ]

    assert [%{"features" => features}] = result["days"]
    refute Map.has_key?(features, "biometric.sleep_minutes")

    encoded = Jason.encode!(result)
    refute encoded =~ invalid_source
    refute encoded =~ "legacy-invalid-source"
  end

  test "activity and location coverage without measurements stay missing, not zero" do
    seed_activity_without_kcal("2026-06-01")
    seed_environment_without_locations("2026-06-01")

    assert {:ok, %{"days" => [day]}} =
             Features.build(~D[2026-06-01], ~D[2026-06-01])

    refute Map.has_key?(day["features"], "health.active_kcal")
    refute Map.has_key?(day["features"], "location.home_hours")
    refute Map.has_key?(day["features"], "location.travel_day")
    refute Map.has_key?(day["features"], "location.place_count")
    assert day["features"]["location.location_hours"]["value"] == 0.0
  end

  test "one observed place without a configured home does not invent a non-travel day" do
    seed_environment_without_home("2026-06-01")

    assert {:ok, %{"days" => [day]}} =
             Features.build(~D[2026-06-01], ~D[2026-06-01])

    assert day["features"]["location.place_count"]["value"] == 1.0
    refute Map.has_key?(day["features"], "location.home_hours")
    refute Map.has_key?(day["features"], "location.travel_day")
  end

  test "mood and symptom range features exclude unconfirmed or unaccepted observations" do
    seed_mood("2026-06-01", %{valence: 8, stress: 2})

    assert {:ok, _} =
             Mcp.Mood.observe(
               %{
                 "observed_at" => "2026-06-01T14:00:00Z",
                 "valence" => 1,
                 "confidence" => 0.8
               },
               caller("agent")
             )

    seed_symptom("2026-06-01", "Headache", 5)

    assert {:ok, _} =
             Mcp.Health.Symptoms.report(
               %{
                 "observed_at" => "2026-06-01T16:00:00Z",
                 "symptom" => "unmapped",
                 "severity" => 9
               },
               caller("owner")
             )

    assert [mood] = Mcp.Mood.daily_features("2026-06-01", "2026-06-01")
    assert mood["confirmed_entry_count"] == 1
    assert mood["valence"]["avg"] == 8.0

    assert [symptoms] = Mcp.Health.Symptoms.daily_features("2026-06-01", "2026-06-01")
    assert symptoms["accepted_observation_count"] == 1
    assert symptoms["severity_avg"] == 5.0
  end

  test "build validates date windows" do
    assert {:error, "from must be <= to"} =
             Features.build(~D[2026-06-02], ~D[2026-06-01])

    assert {:error, msg} = Features.build(~D[2025-01-01], ~D[2026-01-02])
    assert msg =~ "max 366 days"
  end

  defp seed_food(date, kcal, caffeine) do
    Mcp.Repos.Food.insert!(%Mcp.Food.Entry{
      logged_at: 0,
      eaten_at: 0,
      local_date: date,
      input_modality: "text",
      status: "analyzed",
      total_kcal: kcal,
      total_caffeine_mg: caffeine
    })
  end

  defp seed_activity(date, kcal, suffix \\ "one") do
    Mcp.Health.upsert_activity(%{
      "source" => "test",
      "source_event_id" => "act-#{date}-#{suffix}",
      "started_at" => "#{date}T07:00:00Z",
      "ended_at" => "#{date}T08:00:00Z",
      "local_date" => date,
      "activity_kind" => "cardio_steady",
      "active_kcal" => kcal
    })
  end

  defp seed_activity_without_kcal(date) do
    Mcp.Health.upsert_activity(%{
      "source" => "test",
      "source_event_id" => "act-no-kcal-#{date}",
      "started_at" => "#{date}T07:00:00Z",
      "ended_at" => "#{date}T08:00:00Z",
      "local_date" => date,
      "activity_kind" => "walking"
    })
  end

  defp seed_weight(date, kg) do
    Mcp.Health.upsert_body_composition(
      %{
        "source" => "withings",
        "source_event_id" => "weight-#{date}",
        "measured_at" => "#{date}T06:30:00Z",
        "local_date" => date,
        "weight_kg" => kg
      },
      provider_compatibility: true
    )
  end

  defp seed_bio(date, attrs) do
    Mcp.Health.upsert_biometric_daily(
      Map.merge(%{"source" => "whoop", "local_date" => date}, attrs),
      provider_compatibility: true
    )
  end

  defp seed_mood(date, attrs) do
    params =
      %{
        "observed_at" => "#{date}T12:00:00Z",
        "valence" => attrs.valence,
        "stress" => attrs.stress,
        "labels" => []
      }

    assert {:ok, _} = Mcp.Mood.report(params, caller("owner"))
  end

  defp seed_symptom(date, symptom, severity) do
    assert {:ok, _} =
             Mcp.Health.Symptoms.report(
               %{
                 "observed_at" => "#{date}T15:00:00Z",
                 "symptom" => symptom,
                 "severity" => severity,
                 "canonical_symptom" => symptom
               },
               caller("owner")
             )
  end

  defp seed_music(date) do
    {:ok, _stats} =
      Mcp.Music.reconcile_window(
        [
          %{"uts" => unix!("#{date}T08:00:00Z"), "artist" => "A", "track" => "One"},
          %{"uts" => unix!("#{date}T09:00:00Z"), "artist" => "B", "track" => "Two"}
        ],
        unix!("#{date}T00:00:00Z"),
        unix!("#{date}T23:59:59Z") + 1
      )
  end

  defp unix!(iso) do
    {:ok, datetime, 0} = DateTime.from_iso8601(iso)
    DateTime.to_unix(datetime)
  end

  defp seed_environment(date) do
    assert {:ok, _} =
             Mcp.Environment.upsert_place(%{
               provider: "test",
               provider_id: "home",
               label: "Home",
               canonical_label: "Home",
               latitude: 48.2,
               longitude: 16.3,
               timezone: "Europe/Vienna",
               home: true
             })

    place = Mcp.Environment.find_place("test", "home")

    assert {:ok, _} =
             Mcp.Environment.upsert_environment_day(%{
               local_date: date,
               primary_place_id: place.id,
               locations: [%{"place_id" => place.id, "hours" => 24}],
               location_hours: 24,
               weather_hours: 24,
               air_quality_hours: 24,
               pollen_hours: 24,
               temperature_mean_c: 22.0,
               temperature_max_c: 26.0,
               precipitation_sum_mm: 0.5,
               sunshine_hours: 7.0,
               daylight_hours: 15.0,
               european_aqi_mean: 32.0,
               pm2_5_mean_ug_m3: 8.0,
               grass_pollen_max_grains_m3: 12.0,
               provider: "open_meteo",
               attribution: "test",
               modeled: true
             })
  end

  defp seed_environment_without_locations(date) do
    assert {:ok, _} =
             Mcp.Environment.upsert_place(%{
               provider: "test",
               provider_id: "weather-only",
               label: "Weather grid",
               canonical_label: "Weather grid",
               latitude: 48.2,
               longitude: 16.3,
               timezone: "Europe/Vienna"
             })

    place = Mcp.Environment.find_place("test", "weather-only")

    assert {:ok, _} =
             Mcp.Environment.upsert_environment_day(%{
               local_date: date,
               primary_place_id: place.id,
               locations: [],
               location_hours: 0,
               provider: "open_meteo",
               attribution: "test"
             })
  end

  defp seed_environment_without_home(date) do
    assert {:ok, _} =
             Mcp.Environment.upsert_place(%{
               provider: "test",
               provider_id: "observed-place",
               label: "Observed place",
               canonical_label: "Observed place",
               latitude: 48.2,
               longitude: 16.3,
               timezone: "Europe/Vienna"
             })

    place = Mcp.Environment.find_place("test", "observed-place")

    assert {:ok, _} =
             Mcp.Environment.upsert_environment_day(%{
               local_date: date,
               primary_place_id: place.id,
               locations: [%{"place_id" => place.id, "hours" => 24}],
               location_hours: 24,
               provider: "open_meteo",
               attribution: "test"
             })
  end

  defp caller(source) do
    %{"source" => source, "recorded_by" => source, "connection_id" => source}
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
