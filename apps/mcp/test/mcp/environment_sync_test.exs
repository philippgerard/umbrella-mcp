defmodule Mcp.EnvironmentSyncTest do
  use ExUnit.Case, async: false

  alias Mcp.Environment
  alias Mcp.Environment.Sync

  @friday ~D[2000-01-07]
  @saturday ~D[2000-01-08]

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Environment, shared: true)
    previous_home = Application.get_env(:mcp, :environment_home_location)
    previous_recorder = Application.get_env(:mcp, :sync_failures_record)
    Application.put_env(:mcp, :environment_home_location, "Example City, XA")

    on_exit(fn ->
      if previous_home do
        Application.put_env(:mcp, :environment_home_location, previous_home)
      else
        Application.delete_env(:mcp, :environment_home_location)
      end

      if previous_recorder do
        Application.put_env(:mcp, :sync_failures_record, previous_recorder)
      else
        Application.delete_env(:mcp, :sync_failures_record)
      end

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "scheduled sync self-gates until its required configuration exists" do
    keys = [
      :environment_sync_enabled,
      :caldav_base_url,
      :caldav_username,
      :caldav_password
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:mcp, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)
    end)

    Application.put_env(:mcp, :environment_sync_enabled, true)
    Application.delete_env(:mcp, :environment_home_location)

    assert {:ok, %{status: :disabled}} =
             Sync.run(geocode: fn _, _ -> flunk("unconfigured Weather must not geocode") end)

    Application.put_env(:mcp, :environment_home_location, "Example City, XA")
    Application.delete_env(:mcp, :caldav_base_url)
    Application.delete_env(:mcp, :caldav_username)
    Application.delete_env(:mcp, :caldav_password)

    assert {:ok, %{status: :disabled}} =
             Sync.reconcile_locations(
               calendar: fn _ -> flunk("unconfigured Location must not read CalDAV") end
             )
  end

  test "Friday arrival remains the Saturday location until a return anchor exists" do
    assert {:ok, %{status: :ok, retryable?: false}} = run_complete()

    saturday = Environment.get_environment_day(@saturday)
    destination = Environment.find_place("open_meteo", "sample-city")

    assert saturday.primary_place_id == destination.id
    assert saturday.location_hours == 24
    assert saturday.weather_hours == 24
    assert saturday.temperature_min_c == 20.0
    assert saturday.temperature_mean_c == 20.0
    assert saturday.temperature_max_c == 20.0
    assert saturday.sunshine_hours == 12.0
    assert saturday.european_aqi_max == 40.0
    assert saturday.grass_pollen_max_grains_m3 == 3.0

    saturday_hours = local_hours(@saturday)
    assert Enum.all?(saturday_hours, &(&1.place_id == destination.id))
    assert Enum.all?(saturday_hours, &(&1.source == "carry_forward"))

    assert %Environment.SyncState{last_error: nil, last_success_at: success} =
             Environment.get_sync_state("weather")

    assert is_integer(success)
  end

  test "weather refresh reads stored locations and never calls CalDAV" do
    owner = self()
    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    home = Environment.find_place("open_meteo", "example-city")
    {from_at, to_at} = local_window(@saturday)

    assert {:ok, 24} =
             Environment.set_manual_location(home, from_at, to_at,
               reason: "live location correction"
             )

    fetch_weather = fn latitude, longitude, from, to ->
      send(owner, {:weather_place, latitude, longitude})
      weather(latitude, longitude, from, to)
    end

    assert {:ok, %{status: :ok}} =
             run_weather(
               calendar: fn _opts -> flunk("Weather must not read CalDAV") end,
               fetch_weather: fetch_weather
             )

    assert_received {:weather_place, 60.1234, 25.5678}
    assert Environment.get_environment_day(@saturday).primary_place_id == home.id
    assert Environment.get_sync_state("weather").last_error == nil
  end

  test "weather defaults to closed historical days while location keeps its planning horizon" do
    now = ~U[2000-01-11 12:00:00Z]

    empty_calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 0}],
         events: []
       }}
    end

    assert {:ok, location_result} =
             Sync.reconcile_locations(
               now: now,
               timezone: "Etc/UTC",
               force: true,
               calendar: empty_calendar,
               geocode: &geocode/2
             )

    assert location_result.from == ~D[2000-01-04]
    assert location_result.to == ~D[2000-01-15]
    assert Environment.get_location_hour(~U[2000-01-15 10:00:00Z])

    home = Environment.home_place()

    assert {:ok, _} =
             Environment.upsert_environment_hour(%{
               place_id: home.id,
               observed_at: ~U[2000-01-11 10:00:00Z],
               provider: "open_meteo",
               raw_weather: %{"temperature_2m" => 20.0},
               raw_air: %{"european_aqi" => 30.0}
             })

    assert {:ok, _} =
             Environment.upsert_environment_day(%{
               local_date: ~D[2000-01-11],
               primary_place_id: home.id,
               locations: [],
               location_hours: 1,
               weather_hours: 1,
               air_quality_hours: 1,
               pollen_hours: 1,
               provider: "open_meteo",
               attribution: "Open-Meteo",
               modeled: true
             })

    assert {:ok, weather_result} =
             Sync.run(
               now: now,
               timezone: "Etc/UTC",
               force: true,
               geocode: &geocode/2,
               fetch_weather: &weather/4,
               fetch_air_quality: &air_quality/4
             )

    assert weather_result.from == ~D[2000-01-04]
    assert weather_result.to == ~D[2000-01-10]
    refute Environment.get_environment_hour(home, ~U[2000-01-11 10:00:00Z], "open_meteo")
    refute Environment.get_environment_day(~D[2000-01-11])
    assert Environment.get_location_hour(~U[2000-01-15 10:00:00Z])
  end

  test "complete historical provider rows are not fetched again" do
    assert {:ok, %{status: :ok}} = run_complete()

    assert {:ok, result} =
             run_weather(
               fetch_weather: fn _, _, _, _ -> flunk("complete weather was refetched") end,
               fetch_air_quality: fn _, _, _, _ -> flunk("complete air quality was refetched") end
             )

    assert result.status == :ok
    assert result.environment_hours == 0
    assert result.days == 2
  end

  test "a partial CalDAV read retains the previous inferred trip" do
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    assert {:ok, %{status: :ok}} = run_complete()
    before = Environment.get_location_hour(~U[2000-01-08 10:30:00Z])
    weather_state = Environment.get_sync_state("weather")

    partial_calendar = fn _opts ->
      {:ok,
       %{
         events: [],
         complete?: false,
         calendar_results: [
           %{
             calendar: %{"name" => "Travel"},
             status: :error,
             error: "mailbox unavailable"
           }
         ]
       }}
    end

    assert {:ok,
            %{
              status: :partial,
              location_hours: 48,
              location_hours_written: 0,
              retryable?: false,
              errors: [error]
            }} =
             run_location(calendar: partial_calendar)

    assert error =~ "mailbox unavailable"
    after_row = Environment.get_location_hour(~U[2000-01-08 10:30:00Z])
    assert after_row.place_id == before.place_id
    assert after_row.source == before.source
    assert Environment.get_environment_day(@saturday).primary_place_id == before.place_id

    assert Environment.get_sync_state("location").last_error ==
             "CalDAV calendar request failed"

    assert Environment.get_sync_state("location").last_row_count == 0
    assert Environment.get_sync_state("weather") == weather_state

    assert_receive {:sync_failure, failure}
    assert failure.mcp == "environment"
    assert failure.source_id == "location-forecast"
    assert failure.resource == "calendar_reconciliation"
    assert failure.outcome == "failed"
    assert failure.row_count == 0
    assert [%{phase: "calendar", message: message}] = failure.errors
    assert message == "CalDAV calendar request failed"
  end

  test "provider response bodies and coordinates are excluded from diagnostics" do
    test_pid = self()
    private_body = ~s({"latitude":10.123456,"longitude":20.654321,"note":"private-home"})

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    failing_weather = fn _latitude, _longitude, _from, _to ->
      {:error, "Open-Meteo request -> HTTP 500: #{private_body}"}
    end

    assert {:ok, %{status: :partial}} =
             run_weather(fetch_weather: failing_weather)

    current_error = Environment.get_sync_state("weather").last_error
    assert current_error =~ "Open-Meteo request failed (HTTP 500)"
    refute current_error =~ private_body
    refute current_error =~ "private-home"

    assert_receive {:sync_failure, failure}
    assert failure.outcome == "partial"

    assert [%{phase: "provider_fetch", http_status: 500, message: message} | _] =
             failure.errors

    assert message == "Open-Meteo request failed"
    refute inspect(failure) =~ private_body
    refute inspect(failure) =~ "10.123456"
    refute inspect(failure) =~ "20.654321"
    refute inspect(failure) =~ "private-home"
  end

  test "a lock acquisition failure is retained as a failed run" do
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    assert {:error, "weather sync lock could not be acquired"} =
             run_weather(lock_trans: fn _lock_id, _fun -> :aborted end)

    assert_receive {:sync_failure, failure}
    assert failure.outcome == "failed"
    assert failure.row_count == 0
    assert [%{message: "Environment sync failed"}] = failure.errors
    assert Environment.get_sync_state("weather").last_error == "Environment sync failed"
  end

  test "a transient destination geocoder failure cannot reset a complete calendar view to home" do
    assert {:ok, %{status: :ok}} = run_complete()
    before = Environment.get_location_hour(~U[2000-01-08 10:30:00Z])

    failing_geocode = fn
      "Sample City", nil -> {:error, "temporary geocoder outage"}
      query, country_code -> geocode(query, country_code)
    end

    assert {:ok,
            %{
              status: :partial,
              location_hours_written: 0,
              retryable?: true,
              errors: [error]
            }} =
             run_location(calendar: &complete_calendar/1, geocode: failing_geocode)

    assert error =~ "temporary geocoder outage"
    after_row = Environment.get_location_hour(~U[2000-01-08 10:30:00Z])
    assert after_row.place_id == before.place_id
    assert after_row.source == before.source
    assert Environment.get_environment_day(@saturday).primary_place_id == before.place_id
  end

  test "a valid pre-window frontier supersedes older failure until that frontier is deleted" do
    test_pid = self()
    from_at = ~U[2000-01-07 00:00:00Z]
    to_at = ~U[2000-01-09 00:00:00Z]
    history_at = DateTime.add(from_at, -90 * 86_400, :second)
    old_candidate = "Old Private Destination"

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    old_event = %{
      "uid" => "old-unresolved-route",
      "summary" => "Origin → #{old_candidate}",
      "start" => "1999-11-01T07:00:00Z",
      "end" => "1999-11-01T11:30:00Z",
      "calendar" => "Travel",
      "all_day" => false
    }

    frontier_event = %{
      "uid" => "pre-window-frontier",
      "summary" => "Example City → Sample City",
      "start" => "2000-01-06T07:00:00Z",
      "end" => "2000-01-06T11:30:00Z",
      "calendar" => "Travel",
      "all_day" => false
    }

    calendar = fn opts ->
      send(test_pid, {:calendar_window, opts})

      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 2}],
         events: [old_event, frontier_event]
       }}
    end

    geocode = fn
      ^old_candidate, nil ->
        send(test_pid, {:geocode, old_candidate, nil})
        {:ok, []}

      query, country_code ->
        send(test_pid, {:geocode, query, country_code})
        geocode(query, country_code)
    end

    normalize_city = fn input ->
      send(test_pid, {:normalize_city, input})
      :skip
    end

    assert {:ok,
            %{
              status: :ok,
              location_hours: 48,
              location_hours_written: 48,
              retryable?: false,
              errors: []
            }} =
             run_location(
               calendar: calendar,
               geocode: geocode,
               normalize_city: normalize_city
             )

    assert_received {:calendar_window, %{start: ^history_at, end: ^to_at}}
    assert_received {:geocode, "Sample City", nil}
    refute_received {:geocode, ^old_candidate, nil}
    refute_received {:normalize_city, %{candidate: ^old_candidate}}
    refute_receive {:sync_failure, _attrs}

    destination = Environment.find_place("open_meteo", "sample-city")

    assert Enum.all?(local_hours(@friday) ++ local_hours(@saturday), fn row ->
             row.place_id == destination.id
           end)

    assert %Environment.SyncState{last_error: nil, last_row_count: 48} =
             Environment.get_sync_state("location")

    deleted_frontier_calendar = fn opts ->
      send(test_pid, {:calendar_window, opts})

      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 1}],
         events: [old_event]
       }}
    end

    assert {:ok,
            %{
              status: :partial,
              location_hours: 48,
              location_hours_written: 0,
              retryable?: false,
              errors: [error]
            }} =
             run_location(
               calendar: deleted_frontier_calendar,
               geocode: geocode,
               normalize_city: normalize_city
             )

    assert error =~ "no geocoding match"
    assert_received {:calendar_window, %{start: ^history_at, end: ^to_at}}
    assert_received {:geocode, ^old_candidate, nil}

    assert Enum.all?(local_hours(@friday) ++ local_hours(@saturday), fn row ->
             row.place_id == destination.id
           end)

    assert_receive {:sync_failure, %{outcome: "failed", row_count: 0}}
    assert Environment.get_sync_state("location").last_row_count == 0
  end

  test "a relevant historical provider failure remains retryable and preserves existing rows" do
    test_pid = self()
    from_at = ~U[2000-01-07 00:00:00Z]
    to_at = ~U[2000-01-09 00:00:00Z]
    history_at = DateTime.add(from_at, -90 * 86_400, :second)
    failing_candidate = "Unreachable City"

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    snapshot = fn ->
      [@friday, @saturday]
      |> Enum.flat_map(&local_hours/1)
      |> Enum.map(fn row ->
        {
          row.hour_at,
          row.place_id,
          row.source,
          row.confidence,
          row.reason,
          row.anchor_at,
          row.evidence_uid,
          row.evidence_href,
          row.evidence_etag,
          row.manual
        }
      end)
    end

    before = snapshot.()
    assert length(before) == 48

    calendar = fn opts ->
      send(test_pid, {:calendar_window, opts})

      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 1}],
         events: [
           %{
             "uid" => "relevant-historical-provider-failure",
             "summary" => "Origin → #{failing_candidate}",
             "start" => "2000-01-05T07:00:00Z",
             "end" => "2000-01-05T11:30:00Z",
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    failing_geocode = fn
      ^failing_candidate, nil ->
        {:error,
         %{
           message: "Open-Meteo geocoding request failed (HTTP 503): upstream failure",
           retryable: true
         }}

      query, country_code ->
        geocode(query, country_code)
    end

    assert {:ok,
            %{
              status: :partial,
              location_hours: 48,
              location_hours_written: 0,
              retryable?: true,
              errors: [error]
            }} =
             run_location(
               calendar: calendar,
               geocode: failing_geocode,
               normalize_city: fn _input ->
                 flunk("a provider failure must not reach the city normalizer")
               end
             )

    assert error =~ "Open-Meteo geocoding request failed (HTTP 503)"
    assert_received {:calendar_window, %{start: ^history_at, end: ^to_at}}
    assert snapshot.() == before

    assert_receive {:sync_failure, failure}
    assert failure.outcome == "failed"
    assert failure.row_count == 0

    assert [
             %{
               phase: "location_resolution",
               kind: "unresolved_location",
               http_status: 503,
               retryable: true,
               message: message
             }
           ] = failure.errors

    assert message =~ "Geocoding failed for a calendar travel destination"
    assert message =~ ~r/\(calendar event [0-9a-f]{12}\)/
    refute inspect(failure) =~ failing_candidate
    assert Environment.get_sync_state("location").last_row_count == 0
  end

  test "same-time location conflicts retain only a fixed privacy-safe diagnostic" do
    test_pid = self()

    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 2}],
         events: [
           %{
             "uid" => "conflicting-sample",
             "summary" => "Origin → Sample City",
             "start" => "2000-01-06T07:00:00Z",
             "end" => "2000-01-06T11:30:00Z",
             "calendar" => "Travel",
             "all_day" => false
           },
           %{
             "uid" => "conflicting-alternate",
             "summary" => "Origin → Alternate City",
             "start" => "2000-01-06T08:00:00Z",
             "end" => "2000-01-06T11:30:00Z",
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    conflict_geocode = fn
      "Alternate City", nil ->
        {:ok,
         [
           place(
             "alternate-city",
             "Alternate City, Alternate Region",
             30.1234,
             40.5678,
             "XC"
           )
         ]}

      query, country_code ->
        geocode(query, country_code)
    end

    assert {:ok,
            %{
              status: :partial,
              location_hours_written: 0,
              retryable?: false,
              errors: [raw_error]
            }} =
             run_location(calendar: calendar, geocode: conflict_geocode)

    assert raw_error =~ "conflicting calendar locations have equal confidence at the same time"

    assert_receive {:sync_failure, failure}
    assert failure.outcome == "failed"
    assert failure.row_count == 0

    assert [
             %{
               phase: "location_resolution",
               kind: "unresolved_location",
               retryable: false,
               message: message
             } = diagnostic
           ] = failure.errors

    refute Map.has_key?(diagnostic, :http_status)
    assert message =~ "Calendar travel evidence conflicts at the same time"
    assert message =~ ~r/\(calendar event [0-9a-f]{12}\)/
    refute inspect(failure) =~ "Sample City"
    refute inspect(failure) =~ "Alternate City"
  end

  test "partial Location accounting distinguishes retained coverage from filled gaps" do
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    assert {:ok, %{status: :ok, location_hours: 24, location_hours_written: 24}} =
             run_location(calendar: &complete_calendar/1, to: @friday)

    partial_calendar = fn _opts ->
      {:ok,
       %{
         events: [],
         complete?: false,
         calendar_results: [
           %{
             calendar: %{"name" => "Travel"},
             status: :error,
             error: "CalDAV REPORT https://example.invalid failed: connection refused"
           }
         ]
       }}
    end

    assert {:ok,
            %{
              status: :partial,
              location_hours: 48,
              location_hours_written: 24,
              retryable?: true
            }} = run_location(calendar: partial_calendar)

    assert length(local_hours(@friday)) == 24
    assert length(local_hours(@saturday)) == 24
    assert Environment.get_sync_state("location").last_row_count == 24

    assert_receive {:sync_failure, failure}
    assert failure.outcome == "partial"
    assert failure.row_count == 24
  end

  test "Location retry classification reads provider failures, not calendar candidate text" do
    refute Sync.retryable_error?(
             "no geocoding match for \"HTTP 503 Temporary Unavailable Cafe\" " <>
               "(calendar event 0123456789ab)"
           )

    assert Sync.retryable_error?(
             "geocoding failed for \"Sample City\": " <>
               "Open-Meteo geocoding request failed (HTTP 503): upstream failure " <>
               "(calendar event 0123456789ab)"
           )

    assert Sync.retryable_error?(
             "geocoding failed for \"no geocoding match for Private Cafe\": " <>
               "Open-Meteo geocoding request failed (HTTP 503): upstream failure " <>
               "(calendar event 0123456789ab)"
           )

    assert Sync.retryable_error?(
             "geocoding failed for \"Sample City\": " <>
               "Open-Meteo geocoding request failed (HTTP 503): first line\nsecond line " <>
               "(calendar event 0123456789ab)"
           )

    refute Sync.retryable_error?(
             "geocoding failed for \"Sample City\": " <>
               "Open-Meteo geocoding request failed (HTTP 400): body mentions HTTP 503 " <>
               "(calendar event 0123456789ab)"
           )

    assert Sync.retryable_error?(
             "home location could not be resolved: " <>
               "Open-Meteo geocoding request failed (HTTP 503): upstream failure"
           )

    refute Sync.retryable_error?(
             "home location could not be resolved: " <>
               "Open-Meteo geocoding request failed (HTTP 400): invalid query"
           )

    assert Sync.retryable_error?(
             "CalDAV calendar request failed: " <>
               "CalDAV REPORT https://example.invalid failed: connection refused"
           )

    assert Sync.retryable_error?("CalDAV calendar request failed: CalDAV calendar fetch exited")

    assert Sync.retryable_error?(
             "CalDAV calendar request failed: " <>
               "CalDAV REPORT https://example.invalid -> HTTP 503: upstream failure"
           )

    refute Sync.retryable_error?(
             "CalDAV calendar request failed: " <>
               "CalDAV REPORT https://example.invalid -> HTTP 400: invalid query"
           )

    refute Sync.retryable_error?(
             "CalDAV calendar request failed: " <>
               "CalDAV REPORT response at https://example.invalid/failed:marker omitted"
           )

    refute Sync.retryable_error?(
             "CalDAV calendar request failed: " <>
               "CalDAV REPORT response at https://example.invalid/-> HTTP 503 omitted"
           )

    refute Sync.retryable_error?(
             "CalDAV calendar request failed: " <>
               "CalDAV calendar-data is invalid: timed out or exited"
           )
  end

  test "provider failure diagnostics cannot be reclassified by calendar candidate text" do
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 1}],
         events: [
           %{
             "uid" => "adversarial-provider-candidate",
             "summary" => "Origin → no geocoding match for Private Cafe",
             "start" => "2000-01-07T07:00:00Z",
             "end" => "2000-01-07T11:30:00Z",
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    failing_geocode = fn
      "no geocoding match for Private Cafe", nil ->
        {:error,
         %{
           message: "Open-Meteo geocoding request failed (HTTP 503): upstream failure",
           retryable: true
         }}

      query, country_code ->
        geocode(query, country_code)
    end

    assert {:ok, %{status: :partial, retryable?: true}} =
             run_location(calendar: calendar, geocode: failing_geocode)

    assert_receive {:sync_failure, failure}

    assert [
             %{
               phase: "location_resolution",
               kind: "unresolved_location",
               http_status: 503,
               retryable: true,
               message: message
             }
           ] = failure.errors

    assert message =~ "Geocoding failed for a calendar travel destination"
    refute inspect(failure) =~ "Private Cafe"
    refute message =~ "had no geocoding match"
  end

  test "a postal street location resolves at city level and completes the sync" do
    owner = self()

    calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 1}],
         events: [
           %{
             "uid" => "address-stay",
             "summary" => "Hotel stay",
             "location" => "Example Street 42 99999 Sample City, XB",
             "start" => "2000-01-07T13:00:00Z",
             "end" => "2000-01-09T09:00:00Z",
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    address_geocode = fn query, country_code ->
      send(owner, {:geocode, query, country_code})
      geocode(query, country_code)
    end

    assert {:ok, %{status: :ok, errors: []}} =
             run_location(calendar: calendar, geocode: address_geocode)

    assert {:ok, %{status: :ok}} = run_weather()

    assert_received {:geocode, "Sample City", "XB"}
    refute_received {:geocode, "Example Street 42 99999 Sample City", "XB"}

    destination = Environment.find_place("open_meteo", "sample-city")
    assert Environment.get_environment_day(@saturday).primary_place_id == destination.id
    assert Environment.get_sync_state("location").last_error == nil
  end

  test "flight destinations normalize to cities and retire obsolete calendar places" do
    owner = self()

    assert {:ok, legacy} =
             Environment.upsert_place(%{
               name: "QXZ",
               country_code: nil,
               latitude: 10.45,
               longitude: -20.85,
               timezone: "Etc/UTC",
               provider: "calendar_geo",
               provider_id: "10.45,-20.85"
             })

    stale_hour = DateTime.from_iso8601("2000-01-07T12:00:00Z") |> elem(1)

    assert {:ok, _} =
             Environment.upsert_environment_hour(%{
               place_id: legacy.id,
               observed_at: stale_hour,
               provider: "open_meteo",
               temperature_2m: 19.0
             })

    calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 2}],
         events: [
           %{
             "uid" => "flight-to-sample-city",
             "summary" => "Flight QXY → QXZ",
             "location" => "QXZ",
             "start" => "2000-01-07T07:00:00Z",
             "end" => "2000-01-07T11:30:00Z",
             "start_tzid" => "Europe/Berlin",
             "geo" => %{"latitude" => 10.45, "longitude" => -20.85},
             "calendar" => "Travel",
             "all_day" => false
           },
           %{
             "uid" => "second-flight-to-sample-city",
             "summary" => "Flight QXY → QXZ",
             "location" => "QXZ",
             "start" => "2000-01-08T07:00:00Z",
             "end" => "2000-01-08T11:30:00Z",
             "start_tzid" => "Europe/Berlin",
             "geo" => %{"latitude" => 10.45, "longitude" => -20.85},
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    airport =
      place(
        "qxz-airport",
        "Example International Airport, Sample Region",
        10.45,
        -20.85,
        "XB"
      )
      |> Map.merge(%{timezone: "Etc/UTC", feature_code: "AIRP"})

    city =
      place("sample-city", "Sample City, Sample Region", 10.4321, -20.8765, "XB")
      |> Map.merge(%{name: "Sample City", timezone: "Etc/UTC", feature_code: "PPLC"})

    flight_geocode = fn
      "QXZ", nil ->
        send(owner, {:geocode, "QXZ", nil})
        {:ok, [airport]}

      "Sample City", "XB" ->
        send(owner, {:geocode, "Sample City", "XB"})
        {:ok, [city]}

      query, country_code ->
        geocode(query, country_code)
    end

    normalize_city = fn input ->
      send(owner, {:normalize_city, input})
      {:ok, %{city: "Sample City", country_code: "XB"}}
    end

    assert {:ok, %{status: :ok}} =
             run_location(
               calendar: calendar,
               geocode: flight_geocode,
               normalize_city: normalize_city
             )

    assert {:ok, result} = run_weather()

    assert result.status == :ok
    assert result.discarded_environment_hours == 1
    assert result.pruned_places == 1
    assert_received {:geocode, "QXZ", nil}
    assert_received {:normalize_city, %{candidate: "QXZ", kind: :route}}
    assert_received {:geocode, "Sample City", "XB"}
    refute_received {:normalize_city, %{candidate: "QXZ", kind: :route}}

    canonical = Environment.find_place("open_meteo", "sample-city")
    assert canonical.country_code == "XB"
    assert canonical.timezone == "Etc/UTC"
    assert canonical.canonical_label == "Sample City, Sample Region"
    assert Environment.get_environment_day(@saturday).primary_place_id == canonical.id
    refute Environment.find_place("open_meteo", "qxz-airport")
    refute Environment.get_place(legacy.id)
    refute Enum.any?(Environment.list_places(), &(&1.provider == "calendar_geo"))
  end

  test "an unnormalizable flight destination is diagnosed by cause, not as a generic failure" do
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 1}],
         events: [
           %{
             "uid" => "flight-to-private-venue",
             "summary" => "Flight QXY → QXZ",
             "location" => "Privately Named Venue, Sample Street 5",
             "start" => "2000-01-07T07:00:00Z",
             "end" => "2000-01-07T11:30:00Z",
             "start_tzid" => "Europe/Berlin",
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    airport =
      place("qxz-airport", "Example International Airport, Sample Region", 10.45, -20.85, "XB")
      |> Map.merge(%{feature_code: "AIRP"})

    flight_geocode = fn
      "QXZ", nil -> {:ok, [airport]}
      query, country_code -> geocode(query, country_code)
    end

    # The gateway declines to propose a city (an unconfigured or low-confidence
    # answer both surface as :skip), so the airport stays the only match.
    assert {:ok, %{status: :partial, errors: [raw_error]}} =
             run_location(
               calendar: calendar,
               geocode: flight_geocode,
               normalize_city: fn _input -> :skip end
             )

    assert raw_error =~ "geocoding result is not a populated place"

    assert_receive {:sync_failure, failure}
    assert failure.source_id == "location-forecast"
    assert failure.outcome == "partial"

    assert [%{phase: phase, kind: kind, message: message}] = failure.errors
    assert phase == "location_resolution"
    assert kind == "unresolved_location"
    assert message =~ "A calendar route destination could not be reduced to a city"

    # The event is identified only by the resolver's one-way fingerprint, and no
    # calendar content reaches the diagnostics store.
    assert message =~ ~r/\(calendar event [0-9a-f]{12}\)/
    refute inspect(failure) =~ "Privately Named Venue"
    refute inspect(failure) =~ "Sample Street"
    refute inspect(failure) =~ "Environment sync failed"

    assert Environment.get_sync_state("location").last_error =~
             "A calendar route destination could not be reduced to a city"
  end

  test "a weak long travel-calendar address miss does not block actionable anchors" do
    test_pid = self()
    previous_travel_calendars = Application.fetch_env(:mcp, :environment_travel_calendars)

    raw_location =
      "Example Conference Center Main Building West Wing Level Two Floor, 10000 Berlin, DE"

    on_exit(fn ->
      case previous_travel_calendars do
        {:ok, calendars} -> Application.put_env(:mcp, :environment_travel_calendars, calendars)
        :error -> Application.delete_env(:mcp, :environment_travel_calendars)
      end
    end)

    Application.put_env(:mcp, :environment_travel_calendars, ["Travel"])

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 2}],
         events: [
           %{
             "uid" => "weak-address",
             "summary" => "Dinner reservation",
             "location" => raw_location,
             "start" => "2000-01-06T18:00:00Z",
             "end" => "2000-01-06T20:00:00Z",
             "calendar" => "Travel",
             "geo" => %{"latitude" => 52.52, "longitude" => 13.405},
             "all_day" => false
           },
           %{
             "uid" => "outbound",
             "summary" => "Example City → Sample City",
             "start" => "2000-01-07T07:00:00Z",
             "end" => "2000-01-07T11:30:00Z",
             "calendar" => "Travel",
             "all_day" => false
           }
         ]
       }}
    end

    strict_geocode = fn
      ^raw_location, _country_code ->
        flunk("the full calendar address must not reach the geocoder")

      "Dinner reservation", _country_code ->
        flunk("the generic summary must not become a location candidate")

      query, country_code ->
        send(test_pid, {:geocode, query, country_code})
        geocode(query, country_code)
    end

    assert {:ok, %{status: :ok, errors: []}} =
             run_location(
               calendar: calendar,
               geocode: strict_geocode,
               normalize_city: fn _input -> flunk("postcode miss reached the city normalizer") end
             )

    destination = Environment.find_place("open_meteo", "sample-city")
    saturday = Environment.get_location_hour(~U[2000-01-08 10:00:00Z])

    assert saturday.place_id == destination.id
    assert saturday.source == "carry_forward"
    assert saturday.evidence_uid == "outbound"
    assert Environment.get_sync_state("location").last_error == nil
    assert_received {:geocode, "10000", "DE"}
    refute_received {:geocode, "Berlin", "DE"}
    refute_received {:normalize_city, _input}
    refute_received {:geocode, ^raw_location, _country_code}
    refute_received {:geocode, "Dinner reservation", _country_code}
    refute_receive {:sync_failure, _attrs}
  end

  test "complete reconciliation cannot overwrite a bounded manual correction" do
    assert {:ok, %{status: :ok}} = run_complete()
    home = Environment.find_place("open_meteo", "example-city")
    {from_at, to_at} = local_window(@saturday)

    assert {:ok, 24} =
             Environment.set_manual_location(home, from_at, to_at,
               reason: "calendar inferred the wrong city"
             )

    assert {:ok, %{status: :ok}} = run_complete()

    assert Enum.all?(local_hours(@saturday), fn row ->
             row.manual and row.source == "manual" and row.place_id == home.id
           end)

    day = Environment.get_environment_day(@saturday)
    assert day.primary_place_id == home.id
    assert day.temperature_mean_c == 10.0
    assert [%{"manual" => true, "hours" => 24}] = day.locations
  end

  test "a failed air-quality gap refresh preserves weather and retries only air quality" do
    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    assert {:ok, result} =
             run_weather(
               fetch_air_quality: fn _, _, _, _ -> {:error, "temporary CAMS outage"} end
             )

    assert result.status == :partial
    assert result.retryable?
    assert result.stale == ["air_quality_stale", "pollen_stale"]
    assert Enum.all?(result.errors, &String.contains?(&1, "temporary CAMS outage"))

    day = Environment.get_environment_day(@saturday)
    assert day.temperature_mean_c == 20.0
    assert day.european_aqi_max == nil
    assert day.grass_pollen_max_grains_m3 == nil
    assert "air_quality_stale" in day.missing
    assert "pollen_stale" in day.missing
    refute "weather_stale" in day.missing

    owner = self()

    assert {:ok, retry_result} =
             run_weather(
               fetch_weather: fn _, _, _, _ -> flunk("complete weather was refetched") end,
               fetch_air_quality: fn latitude, longitude, from, to ->
                 send(owner, {:air_retry, from, to})
                 air_quality(latitude, longitude, from, to)
               end
             )

    assert retry_result.status == :ok
    assert_received {:air_retry, @friday, @saturday}

    refreshed_day = Environment.get_environment_day(@saturday)
    refute "air_quality_stale" in refreshed_day.missing
    refute "pollen_stale" in refreshed_day.missing
  end

  test "a successful precise place remains cached when another precise place fails" do
    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    assert {:ok, first_place} =
             Environment.upsert_place(%{
               canonical_label: "Precise point one",
               latitude: -12.34560001,
               longitude: 45.6789,
               timezone: "Etc/UTC",
               provider: "owntracks",
               provider_id: "-12.34560001,45.6789"
             })

    assert {:ok, second_place} =
             Environment.upsert_place(%{
               canonical_label: "Precise point two",
               latitude: -12.34560002,
               longitude: 45.6789,
               timezone: "Etc/UTC",
               provider: "owntracks",
               provider_id: "-12.34560002,45.6789"
             })

    {from_at, to_at} = local_window(@friday)
    midpoint = DateTime.add(from_at, 12 * 3_600, :second)

    assert {:ok, 12} =
             Environment.set_manual_location(first_place, from_at, midpoint,
               reason: "first exact OwnTracks point"
             )

    assert {:ok, 12} =
             Environment.set_manual_location(second_place, midpoint, to_at,
               reason: "second exact OwnTracks point"
             )

    failing_weather = fn latitude, longitude, from, to ->
      if latitude == second_place.latitude do
        {:error,
         %{
           message: "Open-Meteo weather request failed (HTTP 503)",
           retryable: true,
           status: 503
         }}
      else
        weather(latitude, longitude, from, to)
      end
    end

    assert {:ok, %{status: :partial, retryable?: true}} =
             run_weather(
               from: @friday,
               to: @friday,
               fetch_weather: failing_weather
             )

    first_rows = Environment.list_environment_hours(first_place.id, from_at, to_at)
    second_rows = Environment.list_environment_hours(second_place.id, from_at, to_at)
    assert length(first_rows) == 12
    assert length(second_rows) == 12
    assert Enum.all?(first_rows, &is_map(&1.raw_weather))
    assert Enum.all?(second_rows, &is_nil(&1.raw_weather))

    owner = self()

    retry_weather = fn latitude, longitude, from, to ->
      send(owner, {:weather_retry, latitude})

      if latitude == first_place.latitude do
        flunk("the successful precise place was refetched")
      else
        weather(latitude, longitude, from, to)
      end
    end

    assert {:ok, %{status: :ok, retryable?: false}} =
             run_weather(
               from: @friday,
               to: @friday,
               fetch_weather: retry_weather,
               fetch_air_quality: fn _, _, _, _ ->
                 flunk("complete air quality was refetched")
               end
             )

    first_latitude = first_place.latitude
    second_latitude = second_place.latitude
    assert_received {:weather_retry, ^second_latitude}
    refute_received {:weather_retry, ^first_latitude}

    assert Environment.get_place(first_place.id).latitude == -12.34560001
    assert Environment.get_place(second_place.id).latitude == -12.34560002
    refute first_place.id == second_place.id
  end

  test "a successful but incomplete provider response cannot make cached data look fresh" do
    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    assert {:ok, result} =
             run_weather(fetch_air_quality: fn _, _, _, _ -> {:ok, []} end)

    assert result.status == :partial
    assert result.stale == ["air_quality_stale", "pollen_stale"]
    assert Enum.any?(result.errors, &String.contains?(&1, "incomplete hourly response"))

    day = Environment.get_environment_day(@saturday)
    assert day.european_aqi_max == nil
    assert "air_quality_stale" in day.missing
    assert "pollen_stale" in day.missing
  end

  test "observation persistence failures become partial syncs with stale domains" do
    assert {:ok, %{status: :ok}} = run_location(calendar: &complete_calendar/1)

    invalid_weather = fn latitude, longitude, from, to ->
      {:ok, rows} = weather(latitude, longitude, from, to)
      {:ok, Enum.map(rows, &Map.put(&1, :temperature_2m, 100.0))}
    end

    assert {:ok, result} =
             run_weather(fetch_weather: invalid_weather)

    assert result.status == :partial

    assert MapSet.new(result.stale) ==
             MapSet.new(["weather_stale", "air_quality_stale", "pollen_stale"])

    assert Enum.any?(result.errors, &String.contains?(&1, "observation persistence failed"))

    day = Environment.get_environment_day(@saturday)
    assert "weather_stale" in day.missing
    assert "air_quality_stale" in day.missing
    assert "pollen_stale" in day.missing
  end

  test "daily aggregate write failures are surfaced instead of counted as success" do
    assert {:ok, %{status: :ok}} = run_complete()

    assert {:ok, result} =
             run_weather(upsert_day: fn _attrs -> {:error, "daily store unavailable"} end)

    assert result.status == :partial
    assert result.days == 0
    assert Enum.any?(result.errors, &String.contains?(&1, "environment-day persistence"))

    assert Environment.get_sync_state("weather").last_error ==
             "Environment persistence failed"
  end

  test "a manual hour before the window does not mask older automatic trip continuity" do
    assert {:ok, %{status: :ok}} = run_complete()

    home = Environment.find_place("open_meteo", "example-city")
    destination = Environment.find_place("open_meteo", "sample-city")
    {from_at, _to_at} = local_window(@friday)
    previous_automatic = DateTime.add(from_at, -7_200, :second)
    previous_manual = DateTime.add(from_at, -3_600, :second)
    old_anchor = DateTime.add(from_at, -91, :day)

    assert {:ok, _} =
             Environment.upsert_location_hour(%{
               hour_at: previous_automatic,
               place_id: destination.id,
               source: "carry_forward",
               confidence: "high",
               reason: "long-running synthetic destination stay",
               anchor_at: old_anchor
             })

    assert {:ok, 1} =
             Environment.set_manual_location(
               home,
               previous_manual,
               from_at,
               reason: "one-hour correction"
             )

    empty_calendar = fn _opts ->
      {:ok,
       %{
         complete?: true,
         calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 0}],
         events: []
       }}
    end

    assert {:ok, %{status: :ok}} = run_location(calendar: empty_calendar)

    assert Enum.all?(local_hours(@saturday), &(&1.place_id == destination.id))
  end

  test "location and weather runs serialize through the shared lock" do
    parent = self()
    supervisor = start_supervised!({Task.Supervisor, []})

    blocking_calendar = fn _opts ->
      send(parent, {:calendar_entered, self()})

      receive do
        :continue -> complete_calendar(%{})
      end
    end

    first =
      Task.Supervisor.async_nolink(supervisor, fn ->
        run_location(calendar: blocking_calendar)
      end)

    assert_receive {:calendar_entered, first_pid}

    second =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(parent, {:sync_started, self()})

        run_weather(
          fetch_weather: fn latitude, longitude, from, to ->
            send(parent, {:weather_entered, self()})
            weather(latitude, longitude, from, to)
          end
        )
      end)

    assert_receive {:sync_started, second_pid}
    refute_receive {:weather_entered, ^second_pid}, 100

    send(first_pid, :continue)
    assert {:ok, %{status: :ok}} = Task.await(first)

    assert_receive {:weather_entered, ^second_pid}, 2_000
    assert {:ok, %{status: :ok}} = Task.await(second)
  end

  defp run_complete do
    with {:ok, %{status: :ok}} <- run_location(calendar: &complete_calendar/1) do
      run_weather()
    end
  end

  defp run_weather(overrides \\ []) do
    defaults = [
      from: @friday,
      to: @saturday,
      now: ~U[2000-01-09 12:00:00Z],
      timezone: "Etc/UTC",
      force: true,
      geocode: &geocode/2,
      fetch_weather: &weather/4,
      fetch_air_quality: &air_quality/4
    ]

    Sync.run(Keyword.merge(defaults, overrides))
  end

  defp run_location(overrides) do
    defaults = [
      from: @friday,
      to: @saturday,
      now: ~U[2000-01-08 12:00:00Z],
      timezone: "Etc/UTC",
      force: true,
      geocode: &geocode/2
    ]

    Sync.reconcile_locations(Keyword.merge(defaults, overrides))
  end

  defp complete_calendar(_opts) do
    {:ok,
     %{
       complete?: true,
       calendar_results: [%{calendar: %{"name" => "Travel"}, status: :ok, event_count: 1}],
       events: [
         %{
           "uid" => "outbound",
           "href" => "/travel/outbound.ics",
           "etag" => "one",
           "summary" => "Example City → Sample City",
           "start" => "2000-01-07T07:00:00Z",
           "end" => "2000-01-07T11:30:00Z",
           "calendar" => "Travel",
           "all_day" => false
         }
       ]
     }}
  end

  defp geocode("Example City", "XA"),
    do: {:ok, [place("example-city", "Example City, Example Region", 60.1234, 25.5678, "XA")]}

  defp geocode("Sample City", nil),
    do: {:ok, [place("sample-city", "Sample City, Sample Region", 10.4321, -20.8765, "XB")]}

  defp geocode("Sample City", "XB"), do: geocode("Sample City", nil)

  defp geocode(_query, _country), do: {:ok, []}

  defp place(id, label, latitude, longitude, country_code) do
    %{
      provider: "open_meteo",
      provider_id: id,
      name: label,
      display_name: label,
      country_code: country_code,
      latitude: latitude,
      longitude: longitude,
      timezone: "Etc/UTC"
    }
  end

  defp weather(latitude, _longitude, from, to) do
    temperature = if latitude > 50, do: 10.0, else: 20.0

    {:ok,
     hourly_rows(from, to, fn timestamp ->
       %{
         timestamp: timestamp,
         temperature_2m: temperature,
         apparent_temperature: temperature - 1,
         relative_humidity_2m: 50,
         precipitation: 0.0,
         cloud_cover: 20,
         sunshine_duration: 1_800
       }
     end)}
  end

  defp air_quality(_latitude, _longitude, from, to) do
    {:ok,
     hourly_rows(from, to, fn timestamp ->
       %{
         timestamp: timestamp,
         european_aqi: 40,
         pm2_5: 6,
         pm10: 10,
         nitrogen_dioxide: 12,
         ozone: 50,
         alder_pollen: nil,
         birch_pollen: 1,
         grass_pollen: 3,
         mugwort_pollen: 0,
         olive_pollen: nil,
         ragweed_pollen: 0
       }
     end)}
  end

  defp hourly_rows(from, to, build) do
    for date <- Date.range(from, to), hour <- 0..23 do
      timestamp = DateTime.new!(date, Time.new!(hour, 0, 0), "Etc/UTC") |> DateTime.to_unix()
      build.(timestamp)
    end
  end

  defp local_hours(date) do
    {from_at, to_at} = local_window(date)
    Environment.list_location_hours(from_at, to_at)
  end

  defp local_window(date) do
    from_at =
      DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

    to_at =
      DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")

    {from_at, to_at}
  end
end
