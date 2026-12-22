defmodule Mcp.EnvironmentStorageTest do
  use ExUnit.Case, async: false

  alias Mcp.Environment
  alias Mcp.Repos.Environment, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp place(label, provider_id, overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          canonical_label: label,
          country_code: "DE",
          latitude: 52.52,
          longitude: 13.405,
          timezone: "Europe/Berlin",
          provider: "open_meteo",
          provider_id: provider_id
        },
        overrides
      )

    assert {:ok, stored} = Environment.upsert_place(attrs)
    stored
  end

  defp hour!(iso) do
    iso
    |> DateTime.from_iso8601()
    |> then(fn {:ok, datetime, 0} -> DateTime.to_unix(datetime) end)
  end

  defp automatic(hour, place_id, overrides \\ %{}) do
    Map.merge(
      %{
        hour_at: hour,
        place_id: place_id,
        source: "carry_forward",
        confidence: "medium",
        reason: "last confirmed place"
      },
      overrides
    )
  end

  defp day_attrs(date, place_id, overrides \\ %{}) do
    Map.merge(
      %{
        local_date: date,
        primary_place_id: place_id,
        locations: [
          %{
            "place_id" => place_id,
            "from" => "#{date}T00:00:00Z",
            "to" => "#{date}T23:00:00Z",
            "hours" => 24
          }
        ],
        sunshine_hours: 6.25,
        daylight_hours: 16.0,
        temperature_min_c: 12.0,
        temperature_mean_c: 18.0,
        temperature_max_c: 24.0,
        apparent_temperature_min_c: 11.0,
        apparent_temperature_mean_c: 18.5,
        apparent_temperature_max_c: 25.0,
        precipitation_sum_mm: 0.0,
        european_aqi_mean: 31.0,
        european_aqi_max: 42.0,
        grass_pollen_max_grains_m3: nil,
        location_hours: 24,
        weather_hours: 24,
        air_quality_hours: 24,
        pollen_hours: 0,
        missing: ["pollen"],
        provider: "open_meteo",
        attribution: "Weather data by Open-Meteo.com (CC BY 4.0)",
        modeled: true
      },
      overrides
    )
  end

  test "city normalizations cache by opaque hash without retaining source text" do
    source_hash = String.duplicate("a", 64)

    assert {:ok, stored} =
             Environment.upsert_location_normalization(%{
               source_hash: source_hash,
               city: " Rome ",
               country_code: "it",
               confidence: "high",
               model: "google/gemini-3.5-flash",
               candidate: "FCO"
             })

    assert stored.source_hash == source_hash
    assert stored.city == "Rome"
    assert stored.country_code == "IT"
    assert stored.confidence == "high"
    assert stored.created_at == stored.updated_at
    refute Map.has_key?(Map.from_struct(stored), :candidate)

    assert cached = Environment.get_location_normalization(source_hash)
    assert cached.city == "Rome"

    assert {:ok, updated} =
             Environment.upsert_location_normalization(%{
               source_hash: source_hash,
               city: "Roma",
               country_code: "IT",
               confidence: "high",
               model: "replacement-model"
             })

    assert updated.city == "Roma"
    assert updated.created_at == stored.created_at
    assert updated.model == "replacement-model"
  end

  test "places upsert by provider identity, support geocoder aliases, and keep one home" do
    assert {:ok, berlin} =
             Environment.upsert_place(%{
               display_name: "Berlin, Germany",
               country_code: "de",
               latitude: 52.52,
               longitude: 13.405,
               timezone: "Europe/Berlin",
               provider: :open_meteo,
               provider_id: 2_950_159,
               home: true
             })

    assert berlin.canonical_label == "Berlin, Germany"
    assert berlin.country_code == "DE"
    assert berlin.home
    assert Environment.home_place().id == berlin.id
    assert Environment.find_place("open_meteo", "2950159").id == berlin.id

    assert {:ok, updated} =
             Environment.upsert_place(%{
               name: "Berlin",
               country_code: nil,
               latitude: 52.5201,
               longitude: 13.405,
               timezone: "Europe/Berlin",
               provider: "open_meteo",
               provider_id: "2950159",
               home: true
             })

    assert updated.id == berlin.id
    assert updated.latitude == 52.5201
    assert updated.country_code == "DE"

    assert {:ok, still_home} =
             Environment.upsert_place(%{
               name: "Berlin without an explicit home flag",
               latitude: 52.5202,
               longitude: 13.405,
               timezone: "Europe/Berlin",
               provider: "open_meteo",
               provider_id: "2950159"
             })

    assert still_home.home
    assert still_home.country_code == "DE"
    assert Environment.home_place().id == berlin.id

    vienna =
      place("Vienna, Austria", "2761369", %{
        country_code: "AT",
        latitude: 48.2082,
        longitude: 16.3738,
        timezone: "Europe/Vienna",
        home: true
      })

    assert Environment.home_place().id == vienna.id
    refute Environment.get_place(berlin.id).home
    assert [first, second] = Environment.list_places()
    assert first.id == vienna.id
    assert second.id == berlin.id

    assert {:ok, berlin_again} = Environment.set_home_place(berlin)
    assert berlin_again.home
    assert Environment.home_place().id == berlin.id
  end

  test "place and aligned-hour validation reject invalid ranges before a write" do
    assert {:error, place_changeset} =
             Environment.upsert_place(%{
               canonical_label: "Impossible",
               latitude: 91,
               longitude: 0,
               timezone: "Etc/UTC",
               provider: "manual",
               provider_id: "impossible"
             })

    assert {_, _} = place_changeset.errors[:latitude]

    berlin = place("Berlin", "berlin")

    assert {:error, location_changeset} =
             Environment.upsert_location_hour(
               automatic(hour!("2026-07-10T10:00:00Z") + 1, berlin.id)
             )

    assert {_, _} = location_changeset.errors[:hour_at]

    assert {:error, :invalid_range} =
             Environment.replace_automatic_location_hours(
               hour!("2026-07-10T12:00:00Z"),
               hour!("2026-07-10T10:00:00Z"),
               []
             )
  end

  test "manual location hours survive automatic upserts and range replacement" do
    berlin = place("Berlin", "berlin")

    vienna =
      place("Vienna", "vienna", %{
        country_code: "AT",
        latitude: 48.2082,
        longitude: 16.3738,
        timezone: "Europe/Vienna"
      })

    h10 = hour!("2026-07-10T10:00:00Z")
    h11 = hour!("2026-07-10T11:00:00Z")
    h12 = hour!("2026-07-10T12:00:00Z")
    h13 = hour!("2026-07-10T13:00:00Z")

    rows = Enum.map([h10, h11, h12], &automatic(&1, berlin.id))

    assert {:ok, [_h10, _h11, _h12]} =
             Environment.replace_automatic_location_hours(h10, h13, rows)

    assert {:ok, 1} =
             Environment.set_manual_location(
               vienna,
               DateTime.from_unix!(h11),
               DateTime.from_unix!(h12),
               %{reason: "corrected travel day"}
             )

    assert {:ok, preserved} =
             Environment.upsert_location_hour(
               automatic(h11, berlin.id, %{reason: "new calendar inference"})
             )

    assert preserved.manual
    assert preserved.place_id == vienna.id

    assert {:ok, replaced} =
             Environment.replace_automatic_location_hours(
               h10,
               h13,
               Enum.map([h10, h11, h12], &automatic(&1, berlin.id, %{confidence: "high"}))
             )

    assert length(replaced) == 3
    assert Enum.map(Environment.list_location_hours(h10, h13), & &1.hour_at) == [h10, h11, h12]
    assert [%{hour_at: ^h11}] = Environment.list_location_hours(h11, h12)
    assert Environment.latest_location_hour_before(h12).hour_at == h11
    assert Environment.latest_automatic_location_hour_before(h12).hour_at == h10

    pinned = Environment.get_location_hour(h11 + 1_799)
    assert pinned.place_id == vienna.id
    assert pinned.source == "manual"
    assert pinned.reason == "corrected travel day"
  end

  test "manual intervals expand to every overlapped UTC hour and remain idempotent" do
    vienna = place("Vienna", "vienna")
    from = DateTime.from_iso8601("2026-07-11T13:30:00Z") |> elem(1)
    to = DateTime.from_iso8601("2026-07-11T15:05:00Z") |> elem(1)

    assert {:ok, 3} = Environment.set_manual_location(vienna.id, from, to)
    assert {:ok, 3} = Environment.set_manual_location(vienna.id, from, to)

    first = hour!("2026-07-11T13:00:00Z")
    last_exclusive = hour!("2026-07-11T16:00:00Z")
    rows = Environment.list_location_hours(first, last_exclusive)

    assert Enum.map(rows, & &1.hour_at) == [first, first + 3_600, first + 7_200]
    assert Enum.all?(rows, &(&1.manual and &1.source == "manual" and &1.confidence == "high"))
  end

  test "location audit fields are bounded before hourly storage amplification" do
    vienna = place("Vienna", "vienna")
    from = ~U[2026-07-11 13:00:00Z]
    to = ~U[2026-07-11 14:00:00Z]

    assert {:ok, 1} =
             Environment.set_manual_location(vienna, from, to, %{
               reason: String.duplicate("r", 700),
               evidence_uid: String.duplicate("u", 400),
               evidence_href: String.duplicate("h", 2_500),
               evidence_etag: String.duplicate("e", 700)
             })

    stored = Environment.get_location_hour(from)
    assert String.length(stored.reason) == 500
    assert String.length(stored.evidence_uid) == 255
    assert String.length(stored.evidence_href) == 2_048
    assert String.length(stored.evidence_etag) == 512
  end

  test "environment-hour upserts merge sources, preserve explicit nils, and obey range boundaries" do
    berlin = place("Berlin", "berlin")
    h10 = hour!("2026-07-12T10:00:00Z")
    h11 = hour!("2026-07-12T11:00:00Z")

    assert {:ok, first} =
             Environment.upsert_environment_hour(%{
               place_id: berlin.id,
               timestamp: h10,
               provider: "open_meteo",
               temperature_2m: 21.5,
               sunshine_duration: 1_800.0,
               pm2_5: nil,
               raw_weather: %{"temperature_2m" => 21.5}
             })

    assert {:ok, merged} =
             Environment.upsert_environment_hour(%{
               place_id: berlin.id,
               observed_at: h10,
               provider: "open_meteo",
               european_aqi: 27.0,
               pm2_5: nil,
               raw_air: %{"european_aqi" => 27.0}
             })

    assert merged.id == first.id
    assert merged.temperature_2m == 21.5
    assert merged.european_aqi == 27.0
    assert merged.pm2_5 == nil
    assert merged.raw_weather == %{"temperature_2m" => 21.5}
    assert merged.raw_air == %{"european_aqi" => 27.0}

    assert {:ok, cleared} =
             Environment.upsert_environment_hour(%{
               place_id: berlin.id,
               observed_at: h10,
               provider: "open_meteo",
               temperature_2m: nil
             })

    assert cleared.temperature_2m == nil
    assert cleared.european_aqi == 27.0

    assert {:ok, _} =
             Environment.upsert_environment_hour(%{
               place_id: berlin,
               observed_at: h11,
               provider: "open_meteo",
               temperature_2m: 22.0
             })

    assert [only] = Environment.list_environment_hours(berlin.id, h10, h11)
    assert only.observed_at == h10

    assert Enum.map(
             Environment.list_environment_hours(berlin, h10, h11 + 3_600),
             & &1.observed_at
           ) == [h10, h11]
  end

  test "reconciliation cleanup removes only unassigned cache rows and unreferenced calendar places" do
    canonical = place("Berlin", "berlin")

    obsolete =
      place("BER", "52.36,13.50", %{
        provider: "calendar_geo",
        country_code: nil,
        latitude: 52.36,
        longitude: 13.50
      })

    active =
      place("FCO", "41.79,12.25", %{
        provider: "calendar_geo",
        country_code: nil,
        latitude: 41.79,
        longitude: 12.25,
        timezone: "Europe/Rome"
      })

    h10 = hour!("2026-07-12T10:00:00Z")
    h11 = hour!("2026-07-12T11:00:00Z")
    h12 = hour!("2026-07-12T12:00:00Z")

    assert {:ok, _} = Environment.upsert_location_hour(automatic(h10, active.id))

    for {place_id, hour} <- [{obsolete.id, h10}, {obsolete.id, h11}, {active.id, h10}] do
      assert {:ok, _} =
               Environment.upsert_environment_hour(%{
                 place_id: place_id,
                 observed_at: hour,
                 provider: "open_meteo",
                 temperature_2m: 20.0
               })
    end

    assert {:ok, _} =
             Environment.upsert_environment_day(
               day_attrs("2026-07-12", canonical.id, %{
                 locations: [
                   %{"place_id" => canonical.id, "hours" => 23},
                   %{"place_id" => obsolete.id, "hours" => 1}
                 ]
               })
             )

    assert {:ok, 2} = Environment.delete_unassigned_environment_hours(h10, h12)
    assert Environment.list_environment_hours(obsolete, h10, h12) == []
    assert [_active_hour] = Environment.list_environment_hours(active, h10, h12)

    assert {:ok, 0} = Environment.prune_unreferenced_calendar_geo_places()
    assert Environment.get_place(obsolete.id)
    assert Environment.get_place(active.id)

    assert {:ok, _} =
             Environment.upsert_environment_day(day_attrs("2026-07-12", canonical.id))

    assert {:ok, 1} = Environment.prune_unreferenced_calendar_geo_places()
    refute Environment.get_place(obsolete.id)
    assert Environment.get_place(active.id)
    assert Environment.get_place(canonical.id)
  end

  test "daily aggregates preserve nils, upsert idempotently, and read inclusive ranges" do
    berlin = place("Berlin", "berlin")

    for date <- ~w(2026-07-13 2026-07-14 2026-07-15) do
      assert {:ok, day} = Environment.upsert_environment_day(day_attrs(date, berlin.id))
      assert day.local_date == date
      assert day.grass_pollen_max_grains_m3 == nil
      assert day.locations |> hd() |> Map.fetch!("place_id") == berlin.id
    end

    original = Environment.get_environment_day(~D[2026-07-14])

    assert {:ok, updated} =
             Environment.upsert_environment_day(
               day_attrs("2026-07-14", berlin.id, %{
                 temperature_min_c: nil,
                 temperature_mean_c: nil,
                 temperature_max_c: nil,
                 missing: []
               })
             )

    assert updated.local_date == original.local_date
    assert updated.temperature_min_c == nil
    assert updated.temperature_mean_c == nil
    assert updated.temperature_max_c == nil
    assert updated.missing == []

    assert Enum.map(
             Environment.list_environment_days(~D[2026-07-14], "2026-07-15"),
             & &1.local_date
           ) == ["2026-07-14", "2026-07-15"]

    assert Environment.list_environment_days("2026-07-15", "2026-07-14") == []
  end

  test "sync-state partial updates retain omitted values and explicit nil clears them" do
    success_at = 1_750_000_000_000

    assert {:ok, initial} =
             Environment.record_sync_state("environment", %{
               last_run_at: success_at,
               last_success_at: success_at,
               last_row_count: 48,
               last_error: nil
             })

    assert initial.last_success_at == success_at
    assert initial.last_error == nil

    assert {:ok, failed} =
             Environment.record_sync_state(:environment, %{
               last_run_at: success_at + 1_000,
               last_row_count: 0,
               last_error: "provider unavailable"
             })

    assert failed.last_success_at == success_at
    assert failed.last_error == "provider unavailable"

    assert {:ok, recovered} = Environment.record_sync_state("environment", %{last_error: nil})
    assert recovered.last_success_at == success_at
    assert recovered.last_error == nil
    assert is_integer(recovered.last_run_at)
    assert Environment.get_sync_state(:environment).name == "environment"
  end
end
