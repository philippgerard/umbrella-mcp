defmodule Mcp.EnvironmentToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Environment
  alias Mcp.Tools.{EnvironmentGetDay, EnvironmentGetRange, LocationSet}

  @date ~D[2026-06-20]

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Environment, shared: true)

    previous = %{
      environment_geocode: Application.get_env(:mcp, :environment_geocode),
      environment_enqueue: Application.get_env(:mcp, :environment_enqueue),
      local_tz: Application.get_env(:mcp, :local_tz)
    }

    Application.put_env(:mcp, :local_tz, "Europe/Berlin")

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)

      Enum.each(previous, fn {key, value} ->
        if is_nil(value),
          do: Application.delete_env(:mcp, key),
          else: Application.put_env(:mcp, key, value)
      end)
    end)

    :ok
  end

  test "get_day reports an unmaterialized day without doing remote work" do
    Application.put_env(:mcp, :environment_geocode, fn _, _ -> flunk("read tried to geocode") end)

    assert {:ok, %{"date" => "2026-06-20", "record" => nil}} =
             call_tool(EnvironmentGetDay, %{date: "2026-06-20"})
  end

  test "get_range enforces inclusive ordering and the 31-day bound" do
    assert {:ok, %{"from" => "2026-06-01", "to" => "2026-06-30", "days" => []}} =
             call_tool(EnvironmentGetRange, %{from: "2026-06-01", to: "2026-06-30"})

    assert {:error, "from must be <= to"} =
             call_tool(EnvironmentGetRange, %{from: "2026-06-02", to: "2026-06-01"})

    assert {:error, message} =
             call_tool(EnvironmentGetRange, %{from: "2026-06-01", to: "2026-07-02"})

    assert message =~ "max 31 days"
  end

  test "presenter nests the stored record, retains zeroes, prunes nils, and exposes attribution" do
    place = place!("Berlin, Germany", "DE", 52.52, 13.405, "Europe/Berlin", "berlin")

    {:ok, _day} =
      Environment.upsert_environment_day(%{
        local_date: @date,
        primary_place_id: place.id,
        locations: [
          %{
            "place_id" => place.id,
            "label" => place.canonical_label,
            "from" => "2026-06-19T22:00:00Z",
            "to" => "2026-06-20T22:00:00Z",
            "hours" => 24,
            "source" => "home"
          }
        ],
        sunshine_hours: 0.0,
        temperature_min_c: nil,
        temperature_mean_c: 0.0,
        temperature_max_c: 4.0,
        precipitation_sum_mm: 0.0,
        european_aqi_mean: 0.0,
        european_aqi_max: 12.0,
        grass_pollen_max_grains_m3: nil,
        location_hours: 24,
        weather_hours: 24,
        air_quality_hours: 24,
        pollen_hours: 0,
        missing: ["pollen"],
        provider: "open_meteo",
        attribution: "Weather: Open-Meteo; air quality and pollen: CAMS (CC BY 4.0)",
        modeled: true
      })

    assert {:ok, %{"record" => record}} =
             call_tool(EnvironmentGetDay, %{date: Date.to_iso8601(@date)})

    assert record["location"]["primary"]["label"] == "Berlin, Germany"
    assert record["location"]["segments"] |> hd() |> Map.fetch!("hours") == 24
    assert record["weather"]["sunshine_hours"] == 0.0
    assert record["weather"]["precipitation_mm"] == 0.0
    assert record["weather"]["temperature_c"] == %{"mean" => 0.0, "max" => 4.0}
    assert record["air_quality"]["european_aqi"]["mean"] == 0.0
    assert record["pollen"] == %{}
    assert record["missing"] == ["pollen"]
    assert record["attribution"] =~ "Open-Meteo"
    assert record["attribution"] =~ "CAMS"
    assert record["updated_at"] =~ "T"
  end

  test "location.set parses inclusive dates, preserves manual precedence, sets home, and enqueues" do
    parent = self()

    Application.put_env(:mcp, :environment_geocode, fn query, country_code ->
      send(parent, {:geocoded, query, country_code})

      {:ok,
       [
         %{
           provider: "open_meteo",
           provider_id: 2_766_821,
           display_name: "Vienna, Austria",
           country_code: "AT",
           latitude: 48.2082,
           longitude: 16.3738,
           timezone: "Europe/Vienna"
         }
       ]}
    end)

    Application.put_env(:mcp, :environment_enqueue, fn args ->
      send(parent, {:enqueued, args})
      {:ok, :queued}
    end)

    berlin = place!("Berlin, Germany", "DE", 52.52, 13.405, "Europe/Berlin", "berlin", true)
    from = DateTime.new!(@date, ~T[00:00:00], "Europe/Berlin")

    {:ok, automatic} =
      Environment.upsert_location_hour(%{
        hour_at: from,
        place_id: berlin.id,
        source: "home",
        confidence: "high",
        reason: "configured home"
      })

    assert automatic.manual == false

    assert {:ok, result} =
             call_tool(LocationSet, %{
               location: "Vienna",
               country_code: "at",
               from: "2026-06-20",
               to: "2026-06-20",
               set_as_home: true,
               reason: "Stayed after Friday train"
             })

    assert_receive {:geocoded, "Vienna", "AT"}

    assert_receive {:enqueued,
                    %{
                      "force" => true,
                      "from" => "2026-06-20",
                      "to" => "2026-06-20"
                    }}

    assert result["place"]["provider_id"] == "2766821"
    assert result["place"]["home"] == true
    assert result["hours"] == 24
    assert result["refresh_queued"] == true
    assert result["range"]["from"] == "2026-06-19T22:00:00Z"
    assert result["range"]["to"] == "2026-06-20T22:00:00Z"
    assert result["range"]["to_exclusive"] == true
    assert result["requested_range"]["from"] == "2026-06-20T00:00:00+02:00"
    assert result["requested_range"]["to"] == "2026-06-21T00:00:00+02:00"

    vienna = Environment.find_place("open_meteo", "2766821")
    assert Environment.home_place().id == vienna.id

    pinned = Environment.get_location_hour(from)
    assert pinned.place_id == vienna.id
    assert pinned.manual == true
    assert pinned.reason == "Stayed after Friday train"

    # Automatic reconciliation is unable to replace a manually corrected hour.
    {:ok, unchanged} =
      Environment.upsert_location_hour(%{
        hour_at: from,
        place_id: berlin.id,
        source: "calendar",
        confidence: "high",
        reason: "stale calendar evidence"
      })

    assert unchanged.place_id == vienna.id
    assert unchanged.manual == true
  end

  test "location.set distinguishes the requested datetimes from materialized hours" do
    parent = self()
    stub_location_dependencies(parent)
    long_reason = String.duplicate("r", 700)

    assert {:ok, result} =
             call_tool(LocationSet, %{
               location: "Vienna",
               from: "2026-06-20T10:15:00+02:00",
               to: "2026-06-20T11:45:00+02:00",
               reason: long_reason
             })

    assert result["hours"] == 2
    assert result["range"]["from"] == "2026-06-20T08:00:00Z"
    assert result["range"]["to"] == "2026-06-20T10:00:00Z"
    assert result["requested_range"]["from"] == "2026-06-20T08:15:00Z"
    assert result["requested_range"]["to"] == "2026-06-20T09:45:00Z"

    stored = Environment.get_location_hour(~U[2026-06-20 08:30:00Z])
    assert String.length(stored.reason) == 500

    assert_receive {:enqueued, %{"from" => "2026-06-20", "to" => "2026-06-20", "force" => true}}
  end

  test "location.set rejects an oversized interval before geocoding or changing home" do
    berlin = place!("Berlin, Germany", "DE", 52.52, 13.405, "Europe/Berlin", "berlin", true)

    Application.put_env(:mcp, :environment_geocode, fn _, _ ->
      flunk("oversized interval reached geocoding")
    end)

    assert {:error, reason} =
             call_tool(LocationSet, %{
               location: "Vienna",
               from: "2025-01-01",
               to: "2026-07-01",
               set_as_home: true
             })

    assert reason =~ "maximum is 366 days"
    assert Environment.home_place().id == berlin.id
  end

  defp place!(label, country, latitude, longitude, timezone, provider_id, home \\ false) do
    {:ok, place} =
      Environment.upsert_place(%{
        canonical_label: label,
        country_code: country,
        latitude: latitude,
        longitude: longitude,
        timezone: timezone,
        provider: "open_meteo",
        provider_id: provider_id,
        home: home
      })

    place
  end

  defp stub_location_dependencies(parent) do
    Application.put_env(:mcp, :environment_geocode, fn _, _ ->
      {:ok,
       [
         %{
           provider: "open_meteo",
           provider_id: "vienna",
           display_name: "Vienna, Austria",
           country_code: "AT",
           latitude: 48.2082,
           longitude: 16.3738,
           timezone: "Europe/Vienna"
         }
       ]}
    end)

    Application.put_env(:mcp, :environment_enqueue, fn args ->
      send(parent, {:enqueued, args})
      :ok
    end)
  end
end
