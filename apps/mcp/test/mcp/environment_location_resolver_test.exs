defmodule Mcp.Environment.LocationResolverTest do
  use ExUnit.Case, async: true

  alias Mcp.Environment.LocationResolver

  @window_to ~U[2000-01-10 00:00:00Z]

  test "route events produce ordered arrival anchors for outbound and return travel" do
    geocode = geocoder()

    events = [
      event(%{
        "uid" => "return",
        "summary" => "Vienna -> Berlin",
        "start" => "2000-01-09T16:00:00Z",
        "end" => "2000-01-09T18:00:00Z"
      }),
      event(%{
        "uid" => "outbound",
        "summary" => "Berlin → Vienna",
        "start" => "2000-01-07T07:00:00Z",
        "end" => "2000-01-07T11:00:00Z"
      })
    ]

    assert [outbound, return] =
             LocationResolver.resolve(events, geocode: geocode, travel_calendars: [])

    assert outbound.effective_at == ~U[2000-01-07 11:00:00Z]
    assert outbound.place.name == "Vienna"
    assert outbound.source == "calendar"
    assert outbound.confidence == 0.98
    assert outbound.evidence_uid == "outbound"

    assert return.effective_at == ~U[2000-01-09 18:00:00Z]
    assert return.place.name == "Berlin"

    assert_received {:geocode, "Vienna", nil}
    assert_received {:geocode, "Berlin", nil}
  end

  describe "resolve_window_strict/4" do
    test "an unsorted newer historical anchor skips an older failure without provider calls" do
      activation_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      older_failure =
        event(%{
          "uid" => "older-failure",
          "summary" => "Berlin → Missing City",
          "start" => "1999-12-01T07:00:00Z",
          "end" => "1999-12-01T09:00:00Z"
        })

      newer_anchor =
        event(%{
          "uid" => "newer-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> flunk("a superseded historical event reached the geocoder")
        query, country_code -> provider.(query, country_code)
      end

      assert {:ok, [anchor]} =
               LocationResolver.resolve_window_strict(
                 [older_failure, newer_anchor],
                 activation_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input ->
                   flunk("a superseded historical event reached the city normalizer")
                 end,
                 travel_calendars: []
               )

      assert anchor.evidence_uid == "newer-anchor"
      assert anchor.place.name == "Vienna"
      assert_received {:geocode, "Vienna", nil}
      refute_received {:geocode, "Missing City", nil}
    end

    test "a newer historical failure remains relevant despite an older valid anchor" do
      activation_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      older_anchor =
        event(%{
          "uid" => "older-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-02T07:00:00Z",
          "end" => "2000-01-02T11:00:00Z"
        })

      newer_failure =
        event(%{
          "uid" => "newer-failure",
          "summary" => "Vienna → Missing City",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> {:ok, []}
        query, country_code -> provider.(query, country_code)
      end

      assert {:error, reason} =
               LocationResolver.resolve_window_strict(
                 [older_anchor, newer_failure],
                 activation_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input -> :skip end,
                 travel_calendars: []
               )

      assert reason =~ "no geocoding match"
      assert reason =~ ~r/\(calendar event [0-9a-f]{12}\)/
    end

    test "an active or future anchor cannot suppress an unresolved historical location" do
      activation_at = ~U[2000-01-07 00:00:00Z]

      historical_failure =
        event(%{
          "uid" => "historical-failure",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      future_anchor =
        event(%{
          "uid" => "future-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-08T07:00:00Z",
          "end" => "2000-01-08T11:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> {:ok, []}
        "Vienna", nil -> flunk("future providers ran before the required historical frontier")
      end

      assert {:error, reason} =
               LocationResolver.resolve_window_strict(
                 [future_anchor, historical_failure],
                 activation_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input -> :skip end,
                 travel_calendars: []
               )

      assert reason =~ "no geocoding match"
    end

    test "an anchor at the activation boundary covers the first row and skips older history" do
      activation_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      historical_failure =
        event(%{
          "uid" => "historical-failure",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      boundary_anchor =
        event(%{
          "uid" => "boundary-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T20:00:00Z",
          "end" => "2000-01-07T00:00:00Z"
        })

      geocode = fn
        "Missing City", nil ->
          flunk("history older than a boundary anchor reached the geocoder")

        query, country_code ->
          provider.(query, country_code)
      end

      assert {:ok, [anchor]} =
               LocationResolver.resolve_window_strict(
                 [boundary_anchor, historical_failure],
                 activation_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input -> :skip end,
                 travel_calendars: []
               )

      assert anchor.evidence_uid == "boundary-anchor"
      assert anchor.place.name == "Vienna"
      refute_received {:geocode, "Missing City", nil}
    end

    test "a same-time success does not suppress a strict failure in either input order" do
      activation_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      failure =
        event(%{
          "uid" => "same-time-failure",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      success =
        event(%{
          "uid" => "same-time-success",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T08:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> {:ok, []}
        query, country_code -> provider.(query, country_code)
      end

      for events <- [[failure, success], [success, failure]] do
        assert {:error, reason} =
                 LocationResolver.resolve_window_strict(events, activation_at, @window_to,
                   geocode: geocode,
                   normalize_city: fn _input -> :skip end,
                   travel_calendars: []
                 )

        assert reason =~ "no geocoding match"
      end
    end

    test "invalid-time errors cannot be superseded and are selected deterministically" do
      activation_at = ~U[2000-01-07 00:00:00Z]

      invalid_a =
        event(%{
          "uid" => "invalid-time-a",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-01T07:00:00Z",
          "end" => "not-a-datetime"
        })

      invalid_b =
        event(%{
          "uid" => "invalid-time-b",
          "summary" => "Vienna → Berlin",
          "start" => "2000-01-02T07:00:00Z",
          "end" => "also-not-a-datetime"
        })

      later_anchor =
        event(%{
          "uid" => "later-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      reasons =
        for events <- [
              [later_anchor, invalid_a, invalid_b],
              [invalid_b, later_anchor, invalid_a]
            ] do
          assert {:error, reason} =
                   LocationResolver.resolve_window_strict(
                     events,
                     activation_at,
                     @window_to,
                     geocode: geocoder(),
                     travel_calendars: []
                   )

          assert reason =~ "strong travel evidence has an invalid time"
          assert reason =~ ~r/\(calendar event [0-9a-f]{12}\)/
          reason
        end

      assert [_reason] = Enum.uniq(reasons)
    end

    test "an ignored weak event does not stop the search for an older historical anchor" do
      activation_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      older_anchor =
        event(%{
          "uid" => "older-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-02T07:00:00Z",
          "end" => "2000-01-02T11:00:00Z"
        })

      weak =
        event(%{
          "uid" => "weak-event",
          "summary" => "Dinner reservation",
          "location" => "Missing City",
          "calendar" => "Trips",
          "start" => "2000-01-06T18:00:00Z",
          "end" => "2000-01-06T20:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> {:ok, []}
        query, country_code -> provider.(query, country_code)
      end

      assert {:ok, [anchor]} =
               LocationResolver.resolve_window_strict(
                 [weak, older_anchor],
                 activation_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input -> :skip end,
                 travel_calendars: ["Trips"]
               )

      assert anchor.evidence_uid == "older-anchor"
      assert anchor.place.name == "Vienna"
    end

    test "a failure exactly at the activation boundary remains strict" do
      activation_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      boundary_failure =
        event(%{
          "uid" => "boundary-failure",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-06T20:00:00Z",
          "end" => "2000-01-07T00:00:00Z"
        })

      future_anchor =
        event(%{
          "uid" => "future-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-08T07:00:00Z",
          "end" => "2000-01-08T11:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> {:ok, []}
        query, country_code -> provider.(query, country_code)
      end

      assert {:error, reason} =
               LocationResolver.resolve_window_strict(
                 [future_anchor, boundary_failure],
                 activation_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input -> :skip end,
                 travel_calendars: []
               )

      assert reason =~ "no geocoding match"
    end

    test "activation follows the materialization grid in fractional-offset windows" do
      from_at = ~U[2000-01-07 00:30:00Z]
      grid_origin = DateTime.to_unix(from_at)
      provider = geocoder()

      historical_failure =
        event(%{
          "uid" => "historical-failure",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-05T07:00:00Z",
          "end" => "2000-01-05T11:00:00Z"
        })

      grid_aligned_anchor =
        event(%{
          "uid" => "grid-aligned-anchor",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T22:00:00Z",
          "end" => "2000-01-07T00:15:00Z"
        })

      geocode = fn
        "Missing City", nil -> flunk("an anchor covering the first row did not stop history")
        query, country_code -> provider.(query, country_code)
      end

      assert {:ok, [anchor]} =
               LocationResolver.resolve_window_strict(
                 [grid_aligned_anchor, historical_failure],
                 from_at,
                 @window_to,
                 geocode: geocode,
                 normalize_city: fn _input -> :skip end,
                 travel_calendars: []
               )

      assert anchor.evidence_uid == "grid-aligned-anchor"

      assert LocationResolver.activation_epoch(
               ~U[2000-01-07 00:15:00Z],
               grid_origin
             ) == grid_origin
    end

    test "an anchor activating at the upper bound is not resolved" do
      from_at = ~U[2000-01-07 00:00:00Z]
      to_at = ~U[2000-01-09 00:00:00Z]
      provider = geocoder()

      frontier =
        event(%{
          "uid" => "frontier",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      after_horizon =
        event(%{
          "uid" => "after-horizon",
          "summary" => "Vienna → Missing City",
          "start" => "2000-01-08T20:00:00Z",
          "end" => "2000-01-08T23:30:00Z"
        })

      geocode = fn
        "Missing City", nil -> flunk("an anchor outside the output grid reached the provider")
        query, country_code -> provider.(query, country_code)
      end

      assert {:ok, [anchor]} =
               LocationResolver.resolve_window_strict(
                 [after_horizon, frontier],
                 from_at,
                 to_at,
                 geocode: geocode,
                 travel_calendars: []
               )

      assert anchor.evidence_uid == "frontier"

      assert LocationResolver.activation_epoch(
               ~U[2000-01-08 23:30:00Z],
               DateTime.to_unix(from_at)
             ) == DateTime.to_unix(to_at)
    end

    test "equal-confidence locations at the same time fail closed in either input order" do
      from_at = ~U[2000-01-07 00:00:00Z]
      provider = geocoder()

      vienna =
        event(%{
          "uid" => "same-time-vienna",
          "summary" => "Berlin → Vienna",
          "start" => "2000-01-06T07:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      berlin =
        event(%{
          "uid" => "same-time-berlin",
          "summary" => "Vienna → Berlin",
          "start" => "2000-01-06T08:00:00Z",
          "end" => "2000-01-06T11:00:00Z"
        })

      later_provider_failure =
        event(%{
          "uid" => "later-provider-failure",
          "summary" => "Berlin → Missing City",
          "start" => "2000-01-08T07:00:00Z",
          "end" => "2000-01-08T11:00:00Z"
        })

      geocode = fn
        "Missing City", nil -> flunk("a later provider call masked an earlier location conflict")
        query, country_code -> provider.(query, country_code)
      end

      for events <- [
            [later_provider_failure, vienna, berlin],
            [berlin, later_provider_failure, vienna]
          ] do
        assert {:error, reason} =
                 LocationResolver.resolve_window_strict(events, from_at, @window_to,
                   geocode: geocode,
                   travel_calendars: []
                 )

        assert reason =~ "conflicting calendar locations have equal confidence at the same time"
        assert reason =~ ~r/\(calendar event [0-9a-f]{12}\)/
      end
    end

    test "an invalid materialization contract fails closed" do
      from_at = ~U[2000-01-07 00:00:00Z]

      assert {:error, reason} =
               LocationResolver.resolve_window_strict([], from_at, from_at,
                 geocode: geocoder(),
                 travel_calendars: []
               )

      assert reason == "calendar location resolution requires a valid materialization window"

      assert {:error, ^reason} =
               LocationResolver.resolve_window_strict(
                 %{},
                 from_at,
                 @window_to,
                 geocode: geocoder()
               )
    end
  end

  test "ordinary meeting locations and descriptions are not travel evidence" do
    geocode = geocoder()

    events = [
      event(%{
        "summary" => "Quarterly planning",
        "location" => "Vienna",
        "description" => "Travel to Prague after this meeting",
        "calendar" => "Work"
      })
    ]

    assert [] = LocationResolver.resolve(events, geocode: geocode, travel_calendars: ["Travel"])
    refute_received {:geocode, _, _}
  end

  test "bare prose to/nach is ignored while explicit textual transport remains a route" do
    geocode = geocoder()

    ordinary = [
      event(%{"uid" => "intro", "summary" => "Introduction to Vienna"}),
      event(%{"uid" => "planning", "summary" => "Planning trip to Vienna"}),
      event(%{"uid" => "training", "summary" => "How to train your dog"})
    ]

    assert [] = LocationResolver.resolve(ordinary, geocode: geocode, travel_calendars: [])
    refute_received {:geocode, _, _}

    travel = [
      event(%{"uid" => "flight", "summary" => "Flight to Vienna"}),
      event(%{
        "uid" => "train",
        "summary" => "Zug nach Wien",
        "start" => "2000-01-08T07:00:00Z",
        "end" => "2000-01-08T11:00:00Z"
      })
    ]

    assert [flight, train] =
             LocationResolver.resolve(travel, geocode: geocode, travel_calendars: [])

    assert flight.place.name == "Vienna"
    assert flight.confidence == 0.98
    assert train.place.name == "Wien"
    assert train.confidence == 0.98
  end

  test "recognized overnight annotations are removed without stripping geographic parentheses" do
    geocode = geocoder()

    annotated =
      event(%{
        "uid" => "overnight",
        "summary" => "Hotel stay",
        "location" => "Berlin (mit Übernachtung)"
      })

    geographic =
      event(%{
        "uid" => "oder",
        "summary" => "Hotel stay",
        "location" => "Frankfurt (Oder)",
        "start" => "2000-01-08T12:00:00Z",
        "end" => "2000-01-09T09:00:00Z"
      })

    assert [berlin, frankfurt] =
             LocationResolver.resolve([annotated, geographic],
               geocode: geocode,
               travel_calendars: []
             )

    assert berlin.place.name == "Berlin"
    assert frankfurt.place.name == "Frankfurt (Oder)"
    assert_received {:geocode, "Berlin", nil}
    assert_received {:geocode, "Frankfurt (Oder)", nil}
    refute_received {:geocode, "Berlin (mit Übernachtung)", nil}
  end

  test "overnight annotations cannot make multiline or empty locations geocodable" do
    geocode = geocoder()

    events = [
      event(%{
        "uid" => "multiline",
        "summary" => "Hotel stay",
        "location" => "Private Retreat\n(overnight)"
      }),
      event(%{"uid" => "empty", "summary" => "Hotel stay", "location" => "(mit Übernachtung)"}),
      event(%{"uid" => "delimiter", "summary" => "Hotel stay", "location" => "- (overnight)"})
    ]

    assert {:ok, []} =
             LocationResolver.resolve_strict(events,
               geocode: geocode,
               travel_calendars: []
             )

    refute_received {:geocode, _, _}
  end

  test "cancelled, transparent, and events with declined participation are ignored" do
    geocode = geocoder()

    events = [
      event(%{"summary" => "Berlin → Vienna", "status" => "cancelled"}),
      event(%{"summary" => "Berlin → Vienna", "transp" => "transparent"}),
      event(%{
        "summary" => "Berlin → Vienna",
        "attendee_partstats" => ["DECLINED", "declined"]
      }),
      event(%{
        "summary" => "Berlin → Vienna",
        "attendee_partstats" => ["DECLINED", "ACCEPTED"]
      })
    ]

    assert [] = LocationResolver.resolve(events, geocode: geocode, travel_calendars: [])
    refute_received {:geocode, _, _}
  end

  test "hotel and configured travel-calendar stays take effect at their start" do
    geocode = geocoder()

    hotel =
      event(%{
        "uid" => "hotel",
        "summary" => "Hotel Example check-in",
        "location" => "Vienna, AT",
        "calendar" => "Work",
        "start" => "2000-01-07T13:00:00Z",
        "end" => "2000-01-09T09:00:00Z"
      })

    apartment =
      event(%{
        "uid" => "apartment",
        "summary" => "Apartment reservation",
        "location" => "Prague",
        "calendar" => "Trips",
        "start" => "2000-02-01T14:00:00Z",
        "end" => "2000-02-04T09:00:00Z",
        "all_day" => true
      })

    assert [hotel_anchor, apartment_anchor] =
             LocationResolver.resolve([apartment, hotel],
               geocode: geocode,
               travel_calendars: ["trips"]
             )

    assert hotel_anchor.effective_at == ~U[2000-01-07 13:00:00Z]
    assert hotel_anchor.reason == "stay event with concise location"
    assert hotel_anchor.place.country_code == "AT"

    assert apartment_anchor.effective_at == ~U[2000-01-31 23:00:00Z]
    assert apartment_anchor.reason == "configured travel calendar with concise location"

    assert_received {:geocode, "Vienna", "AT"}
    assert_received {:geocode, "Prague", nil}
  end

  test "an opaque street on a configured travel calendar does not block a stronger anchor" do
    geocode = geocoder()

    weak =
      event(%{
        "uid" => "street-only",
        "summary" => "Dinner reservation",
        "location" => "Example Street 42",
        "calendar" => "Trips"
      })

    route =
      event(%{
        "uid" => "actionable-route",
        "summary" => "Berlin → Vienna",
        "start" => "2000-01-08T07:00:00Z",
        "end" => "2000-01-08T11:00:00Z"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([weak, route],
               geocode: geocode,
               normalize_city: fn input ->
                 send(self(), {:normalize_city, input})
                 :skip
               end,
               travel_calendars: ["Trips"]
             )

    assert anchor.evidence_uid == "actionable-route"
    assert anchor.place.name == "Vienna"
    assert_received {:geocode, "Vienna", nil}
    refute_received {:geocode, "Example Street 42", _}
    refute_received {:normalize_city, _}
  end

  test "weak calendar coordinates corroborate a bounded address rejected by the concise limit" do
    raw_location =
      "Example Conference Center Main Building West Wing Level Two Floor, 10000 Berlin, DE"

    event =
      event(%{
        "uid" => "bounded-address",
        "summary" => "Dinner reservation",
        "location" => raw_location,
        "calendar" => "Trips",
        "geo" => %{"latitude" => 52.52, "longitude" => 13.405}
      })

    geocode = fn
      "10000", "DE" ->
        send(self(), {:geocode, "10000", "DE"})
        {:ok, [berlin_place("berlin")]}

      query, country_code ->
        flunk("unexpected geocoder query: #{inspect({query, country_code})}")
    end

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               geocode_geo: geocode,
               travel_calendars: ["Trips"]
             )

    assert anchor.evidence_uid == "bounded-address"
    assert anchor.place.name == "Berlin"
    assert anchor.confidence == 0.82
    assert anchor.reason == "configured travel calendar with calendar coordinates"
    assert_received {:geocode, "10000", "DE"}
    refute_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, ^raw_location, _country_code}
    refute_received {:geocode, "Dinner reservation", _country_code}
  end

  test "a semantic miss from weak calendar coordinates does not block a stronger anchor" do
    raw_location =
      "Example Conference Center Main Building West Wing Level Two Floor, 10000 Berlin, DE"

    weak =
      event(%{
        "uid" => "weak-address",
        "summary" => "Dinner reservation",
        "location" => raw_location,
        "calendar" => "Trips",
        "geo" => %{"latitude" => 52.52, "longitude" => 13.405}
      })

    route =
      event(%{
        "uid" => "actionable-route",
        "summary" => "Berlin → Vienna",
        "start" => "2000-01-08T07:00:00Z",
        "end" => "2000-01-08T11:00:00Z"
      })

    geocode = fn
      "10000", "DE" ->
        send(self(), {:geocode, "10000", "DE"})
        {:ok, []}

      "Vienna", nil ->
        send(self(), {:geocode, "Vienna", nil})
        {:ok, [berlin_place("vienna") |> Map.merge(%{name: "Vienna"})]}

      query, country_code ->
        flunk("unexpected geocoder query: #{inspect({query, country_code})}")
    end

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([weak, route],
               geocode: geocode,
               geocode_geo: geocode,
               normalize_city: fn _input -> flunk("postcode miss reached the city normalizer") end,
               travel_calendars: ["Trips"]
             )

    assert anchor.evidence_uid == "actionable-route"
    assert anchor.place.name == "Vienna"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Vienna", nil}
    refute_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, ^raw_location, _country_code}
    refute_received {:geocode, "Dinner reservation", _country_code}
  end

  test "a provider failure from weak calendar coordinates remains strict" do
    raw_location =
      "Example Conference Center Main Building West Wing Level Two Floor, 10000 Berlin, DE"

    event =
      event(%{
        "summary" => "Dinner reservation",
        "location" => raw_location,
        "calendar" => "Trips",
        "geo" => %{"latitude" => 52.52, "longitude" => 13.405}
      })

    geocode = fn
      "10000", "DE" -> {:error, "temporary geocoder outage"}
      query, country_code -> flunk("unexpected geocoder query: #{inspect({query, country_code})}")
    end

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               geocode_geo: geocode,
               travel_calendars: ["Trips"]
             )

    assert reason =~ "geocoding failed"
    assert reason =~ "temporary geocoder outage"
    refute reason =~ raw_location
  end

  test "candidate text cannot turn a provider failure into a normalizable miss" do
    event =
      event(%{
        "summary" => "Dinner reservation",
        "location" => "no geocoding match cafe",
        "calendar" => "Trips"
      })

    geocode = fn
      "no geocoding match cafe", nil ->
        {:error, "temporary geocoder outage"}
    end

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               normalize_city: fn _input ->
                 flunk("provider failure reached the city normalizer")
               end,
               travel_calendars: ["Trips"]
             )

    assert reason =~ "geocoding failed"
    assert reason =~ "temporary geocoder outage"
  end

  test "candidate text cannot turn a semantic miss into infrastructure failure" do
    event =
      event(%{
        "summary" => "Dinner reservation",
        "location" => "invalid response cafe",
        "calendar" => "Trips"
      })

    assert {:ok, []} =
             LocationResolver.resolve_strict([event],
               geocode: fn "invalid response cafe", nil -> {:ok, []} end,
               normalize_city: fn _input -> :skip end,
               travel_calendars: ["Trips"]
             )
  end

  test "a long comma-delimited private label is not treated as a locality" do
    raw_location =
      "Private Residence Level Two Conference Wing Room Seven 7, Named Family Home, Berlin, DE"

    event =
      event(%{
        "summary" => "Dinner reservation",
        "location" => raw_location,
        "calendar" => "Trips",
        "geo" => %{"latitude" => 52.52, "longitude" => 13.405}
      })

    assert {:ok, []} =
             LocationResolver.resolve_strict([event],
               geocode: fn _query, _country_code -> flunk("private label was geocoded") end,
               geocode_geo: fn _query, _country_code -> flunk("private label was geocoded") end,
               normalize_city: fn _input -> flunk("private label was normalized") end,
               travel_calendars: ["Trips"]
             )
  end

  test "weak calendar coordinates do not make an opaque location actionable" do
    event =
      event(%{
        "summary" => "Dinner reservation",
        "location" => "Example Street 42",
        "calendar" => "Trips",
        "geo" => %{"latitude" => 10.0, "longitude" => 20.0}
      })

    assert {:ok, []} =
             LocationResolver.resolve_strict([event],
               geocode: fn _query, _country_code -> flunk("opaque location was geocoded") end,
               normalize_city: fn _input -> flunk("opaque location was normalized") end,
               travel_calendars: ["Trips"]
             )
  end

  test "an overlong explicit route cannot downgrade to ignorable calendar evidence" do
    event =
      event(%{
        "summary" =>
          "Origin → One Two Three Four Five Six Seven Eight Nine Ten Eleven Twelve Thirteen",
        "location" => "Nowhere",
        "calendar" => "Trips",
        "geo" => %{"latitude" => 10.0, "longitude" => 20.0}
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: fn "Nowhere", nil -> {:ok, []} end,
               normalize_city: fn _input -> :skip end,
               travel_calendars: ["Trips"]
             )

    assert reason =~ "no geocoding match"
  end

  test "explicit travel signals remain strict for opaque locations" do
    cases = [
      event(%{"summary" => "Berlin → Example Street 42"}),
      event(%{"summary" => "Train transfer", "location" => "Example Street 42"}),
      event(%{"summary" => "Hotel reservation", "location" => "Example Street 42"}),
      event(%{"summary" => "Holiday planning", "location" => "Example Street 42"}),
      event(%{
        "summary" => "Train transfer",
        "location" => "Example Street 42",
        "geo" => %{"latitude" => 10.0, "longitude" => 20.0}
      })
    ]

    for explicit <- cases do
      assert {:error, reason} =
               LocationResolver.resolve_strict([explicit],
                 geocode: geocoder(),
                 normalize_city: fn _input ->
                   flunk("an opaque location must not reach the city normalizer")
                 end,
                 travel_calendars: ["Trips"]
               )

      assert reason =~ "cannot be safely reduced"
      assert reason =~ ~r/\(calendar event [0-9a-f]{12}\)/
      refute reason =~ "Example Street"
      refute_received {:geocode, _, _}
    end
  end

  test "a configured travel calendar does not weaken provider failures" do
    event =
      event(%{
        "summary" => "Dinner reservation",
        "location" => "Vienna",
        "calendar" => "Trips"
      })

    geocode = fn query, country_code ->
      send(self(), {:geocode, query, country_code})
      {:error, "temporary geocoder outage"}
    end

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: ["Trips"]
             )

    assert reason =~ "temporary geocoder outage"
    assert_received {:geocode, "Vienna", nil}
  end

  test "calendar coordinates canonicalize BER and FCO using the uniquely nearest provider place" do
    bern =
      berlin_place("bern")
      |> Map.merge(%{
        name: "Bern",
        display_name: "Bern, Switzerland",
        country_code: "CH",
        latitude: 46.948,
        longitude: 7.4474,
        timezone: "Europe/Zurich"
      })

    berlin = berlin_place("berlin")

    fico =
      berlin_place("fico")
      |> Map.merge(%{
        name: "Fico",
        display_name: "Fico, Italy",
        country_code: "IT",
        latitude: 45.0,
        longitude: 9.0,
        timezone: "Europe/Rome"
      })

    rome =
      berlin_place("rome")
      |> Map.merge(%{
        name: "Rome",
        display_name: "Rome, Lazio, Italy",
        country_code: "IT",
        admin1: "Lazio",
        latitude: 41.8919,
        longitude: 12.5113,
        timezone: "Europe/Rome"
      })

    geocode_geo =
      tracking_geo_geocoder(%{
        "BER" => {:ok, [bern, berlin]},
        "FCO" => {:ok, [fico, rome]}
      })

    ber_event =
      event(%{
        "uid" => "ber-arrival",
        "summary" => "Flight arrival",
        "location" => "BER",
        "geo" => %{"latitude" => 52.3667, "longitude" => 13.5033},
        "start_tzid" => "Europe/Rome"
      })

    fco_event =
      event(%{
        "uid" => "fco-arrival",
        "summary" => "Flight arrival",
        "location" => "FCO",
        "start" => "2000-01-08T07:00:00Z",
        "end" => "2000-01-08T11:00:00Z",
        "geo" => %{"latitude" => 41.8003, "longitude" => 12.2389},
        "start_tzid" => "Europe/Berlin"
      })

    assert {:ok, [ber_anchor, fco_anchor]} =
             LocationResolver.resolve_strict([fco_event, ber_event],
               geocode: tracking_geocoder(%{}),
               geocode_geo: geocode_geo,
               travel_calendars: []
             )

    assert ber_anchor.place.provider == "open_meteo"
    assert ber_anchor.place.provider_id == "berlin"
    assert ber_anchor.place.name == "Berlin"
    assert ber_anchor.place.country_code == "DE"
    assert ber_anchor.place.timezone == "Europe/Berlin"
    assert ber_anchor.evidence_uid == "ber-arrival"

    assert fco_anchor.place.provider == "open_meteo"
    assert fco_anchor.place.provider_id == "rome"
    assert fco_anchor.place.name == "Rome"
    assert fco_anchor.place.country_code == "IT"
    assert fco_anchor.place.timezone == "Europe/Rome"

    assert_received {:geocode_geo, "BER", nil}
    assert_received {:geocode_geo, "FCO", nil}
    refute_received {:geocode, _, _}

    ordinary = %{ber_event | "summary" => "Board meeting"}

    assert [] =
             LocationResolver.resolve([ordinary],
               geocode: tracking_geocoder(%{}),
               geocode_geo: geocode_geo,
               travel_calendars: []
             )

    refute_received {:geocode_geo, _, _}
  end

  test "calendar coordinates use the regular geocoder when geocode_geo is not supplied" do
    event =
      event(%{
        "summary" => "Flight arrival",
        "location" => "BER",
        "geo" => %{"latitude" => 52.3667, "longitude" => 13.5033}
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{"BER" => {:ok, [berlin_place("berlin")]}}),
               travel_calendars: []
             )

    assert anchor.place.provider_id == "berlin"
    assert_received {:geocode, "BER", nil}
  end

  test "flight routes resolve an IATA arrival even when LOCATION and GEO describe departure" do
    ham =
      berlin_place("ham")
      |> Map.merge(%{
        name: "Ham",
        display_name: "Ham, France",
        country_code: "FR",
        latitude: 49.75,
        longitude: 3.07,
        timezone: "Europe/Paris",
        feature_code: "PPL"
      })

    hamburg =
      berlin_place("hamburg")
      |> Map.merge(%{
        name: "Hamburg",
        display_name: "Hamburg, Germany",
        latitude: 53.55,
        longitude: 10.0,
        feature_code: "PPLA"
      })

    event =
      event(%{
        "uid" => "xx-123",
        "summary" => "Flug: XX 123 von VIE nach HAM",
        "location" => "Flughafen Wien\n1300 Wien-Flughafen, Österreich",
        "geo" => %{"latitude" => 48.11, "longitude" => 16.57},
        "end" => "2000-05-01T12:00:00Z"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{"Hamburg" => {:ok, [hamburg]}}),
               geocode_geo:
                 tracking_geo_geocoder(%{
                   "HAM" => {:ok, [ham]}
                 }),
               normalize_city: fn input ->
                 send(self(), {:normalize_city, input})
                 {:ok, %{city: "Hamburg", country_code: "DE"}}
               end,
               travel_calendars: []
             )

    assert anchor.place.provider_id == "hamburg"
    assert anchor.place.country_code == "DE"
    assert anchor.place.timezone == "Europe/Berlin"
    assert anchor.effective_at == ~U[2000-05-01 12:00:00Z]
    # The bundled IATA table answers HAM, so the provider (stubbed to rank a
    # same-prefix city ahead of the airport) is never asked.
    refute_received {:geocode_geo, "HAM", nil}
    assert_received {:normalize_city, %{candidate: "HAM", kind: :route}}
    assert_received {:geocode, "Hamburg", "DE"}
    refute_received {:geocode, "HAM", nil}
    refute_received {:geocode, "VIE", nil}
    refute_received {:geocode, "Flughafen Wien", _}
  end

  test "an IATA route never accepts an unrelated city result without an airport reference" do
    bern =
      berlin_place("bern")
      |> Map.merge(%{
        name: "Bern",
        display_name: "Bern, Switzerland",
        country_code: "CH",
        latitude: 46.948,
        longitude: 7.4474,
        timezone: "Europe/Zurich",
        feature_code: "PPLC"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict(
               [event(%{"summary" => "Flug: XX 123 von VIE nach QXZ"})],
               geocode: tracking_geocoder(%{"QXZ" => {:ok, [bern]}}),
               geocode_geo: tracking_geo_geocoder(%{"QXZ" => {:ok, [bern]}}),
               normalize_city: fn _input ->
                 send(self(), :unexpected_normalizer)
                 {:ok, %{city: "Berlin", country_code: "DE"}}
               end,
               travel_calendars: []
             )

    assert reason =~ "no airport geocoding match"
    assert_received {:geocode_geo, "QXZ", nil}
    refute_received {:geocode, "QXZ", nil}
    refute_received :unexpected_normalizer
  end

  test "a non-city airport result is normalized once and re-geocoded as its served city" do
    airport =
      berlin_place("fco-airport")
      |> Map.merge(%{
        name: "Leonardo da Vinci–Fiumicino Airport",
        display_name: "Leonardo da Vinci–Fiumicino Airport, Lazio, Italy",
        country_code: "IT",
        latitude: 41.7935,
        longitude: 12.2526,
        timezone: "Europe/Rome",
        feature_code: "AIRP"
      })

    rome =
      berlin_place("rome")
      |> Map.merge(%{
        name: "Rome",
        display_name: "Rome, Lazio, Italy",
        country_code: "IT",
        latitude: 41.8919,
        longitude: 12.5113,
        timezone: "Europe/Rome",
        feature_code: "PPLC"
      })

    normalize_city = fn input ->
      send(self(), {:normalize_city, input})
      {:ok, %{city: "Rome", country_code: "IT"}}
    end

    event = event(%{"summary" => "Flight BER → FCO"})

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode:
                 tracking_geocoder(%{
                   "FCO" => {:ok, [airport]},
                   "Rome" => {:ok, [rome]}
                 }),
               normalize_city: normalize_city,
               travel_calendars: []
             )

    assert anchor.place.provider_id == "rome"
    assert anchor.place.name == "Rome"
    assert anchor.place.feature_code == "PPLC"
    refute_received {:geocode, "FCO", nil}
    assert_received {:normalize_city, %{candidate: "FCO", kind: :route}}
    assert_received {:geocode, "Rome", "IT"}
  end

  test "an airport normalization must resolve to a nearby city" do
    airport =
      berlin_place("fco-airport")
      |> Map.merge(%{
        name: "Leonardo da Vinci–Fiumicino Airport",
        country_code: "IT",
        latitude: 41.7935,
        longitude: 12.2526,
        timezone: "Europe/Rome",
        feature_code: "AIRP"
      })

    milan =
      berlin_place("milan")
      |> Map.merge(%{
        name: "Milan",
        country_code: "IT",
        latitude: 45.4643,
        longitude: 9.1895,
        timezone: "Europe/Rome",
        feature_code: "PPLA"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict(
               [event(%{"summary" => "Flight BER → FCO"})],
               geocode:
                 tracking_geocoder(%{
                   "FCO" => {:ok, [airport]},
                   "Milan" => {:ok, [milan]}
                 }),
               normalize_city: fn _input ->
                 {:ok, %{city: "Milan", country_code: "IT"}}
               end,
               travel_calendars: []
             )

    assert reason =~ "not a populated place"
    assert_received {:geocode, "Milan", "IT"}
  end

  test "an unresolved postal address gives the normalizer only its coarse locality" do
    normalize_city = fn input ->
      send(self(), {:normalize_city, input})
      {:ok, %{"city" => "Sample City", "country_code" => "XB"}}
    end

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Example Street 42 99999 Sample City"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode:
                 tracking_geocoder(%{"Sample City" => {:ok, [sample_place("sample-city")]}}),
               normalize_city: normalize_city,
               travel_calendars: []
             )

    assert anchor.place.name == "Sample City"
    assert_received {:normalize_city, %{candidate: "Sample City", kind: :stay}}
    assert_received {:geocode, "Sample City", "XB"}
    refute_received {:geocode, "Example Street 42 99999 Sample City", _}
  end

  test "postal locations with calendar coordinates remain private and require provider corroboration" do
    berlin = berlin_place("berlin-postcode")

    event =
      event(%{
        "uid" => "address-event",
        "summary" => "Hotel check-in",
        "location" => "Exampleweg 1 10000 Berlin",
        "geo" => %{"latitude" => 52.521, "longitude" => 13.406},
        "start_tzid" => "Europe/Rome"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode:
                 tracking_geocoder(%{
                   "10000" => {:ok, [berlin]},
                   "Berlin" => {:ok, [berlin]}
                 }),
               geocode_geo: tracking_geo_geocoder(%{}),
               travel_calendars: [],
               home_place: %{canonical_label: "Berlin, Germany", country_code: "DE"}
             )

    assert anchor.place.provider == "open_meteo"
    assert anchor.place.provider_id == "berlin-postcode"
    assert anchor.place.name == "Berlin"
    assert anchor.place.timezone == "Europe/Berlin"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, "Exampleweg 1 10000 Berlin", nil}
    refute_received {:geocode_geo, _, _}
  end

  test "postal provider results must agree with calendar coordinates without disclosing the street" do
    berlin = berlin_place("berlin-postcode")

    event =
      event(%{
        "summary" => "Hotel check-in",
        "location" => "Exampleweg 1 10000 Berlin, DE",
        "geo" => %{"latitude" => 41.8003, "longitude" => 12.2389}
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode:
                 tracking_geocoder(%{
                   "10000" => {:ok, [berlin]},
                   "Berlin" => {:ok, [berlin]}
                 }),
               normalize_city: fn _input ->
                 send(self(), :unexpected_normalizer)
                 {:ok, %{city: "Rome", country_code: "IT"}}
               end,
               travel_calendars: []
             )

    assert reason =~ "calendar coordinates and geocoded address do not agree"
    refute reason =~ "Exampleweg"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, "Exampleweg 1 10000 Berlin", "DE"}
    refute_received :unexpected_normalizer
  end

  test "coordinate corroboration rejects ambiguous nearby provider places" do
    first = berlin_place("berlin-one")
    second = berlin_place("berlin-two") |> Map.put(:name, "Berlin Airport")

    event =
      event(%{
        "summary" => "Flight arrival",
        "location" => "BER",
        "geo" => %{"latitude" => 52.52, "longitude" => 13.405}
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{}),
               geocode_geo: tracking_geo_geocoder(%{"BER" => {:ok, [first, second]}}),
               travel_calendars: []
             )

    assert reason =~ "ambiguous geocoding matches near calendar coordinates"
    assert_received {:geocode_geo, "BER", nil}
  end

  test "coordinate corroboration rejects distant, missing, and failed provider results" do
    event =
      event(%{
        "summary" => "Flight arrival",
        "location" => "BER",
        "geo" => %{"latitude" => 41.8003, "longitude" => 12.2389}
      })

    assert {:error, distant_reason} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{}),
               geocode_geo: tracking_geo_geocoder(%{"BER" => {:ok, [berlin_place("berlin")]}}),
               travel_calendars: []
             )

    assert distant_reason =~ "too far from calendar coordinates"

    assert {:error, missing_reason} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{}),
               geocode_geo: tracking_geo_geocoder(%{"BER" => {:ok, []}}),
               travel_calendars: []
             )

    assert missing_reason =~ "no geocoding match"

    assert {:error, outage_reason} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{}),
               geocode_geo:
                 tracking_geo_geocoder(%{"BER" => {:error, "temporary provider outage"}}),
               travel_calendars: []
             )

    assert outage_reason =~ "geocoding failed"
    assert outage_reason =~ "temporary provider outage"
  end

  test "postal street locations geocode by locality without disclosing the street" do
    geocode = tracking_geocoder(%{"Berlin" => {:ok, [berlin_place("berlin")]}})

    event =
      event(%{
        "uid" => "address-event",
        "summary" => "Apartment reservation",
        "location" => "Exampleweg 1 10000 Berlin",
        "calendar" => "Travel"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               normalize_city: fn _input ->
                 send(self(), :unexpected_normalizer)
                 :skip
               end,
               travel_calendars: ["Travel"],
               home_place: %{canonical_label: "Berlin, Germany", country_code: "DE"}
             )

    assert anchor.place.name == "Berlin"
    assert anchor.evidence_uid == "address-event"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, "Exampleweg 1 10000 Berlin", nil}
    refute_received :unexpected_normalizer
  end

  test "postal street locations corroborate postcode and locality" do
    berlin = berlin_place("berlin-postcode")
    geocode = tracking_geocoder(%{"10000" => {:ok, [berlin]}, "Berlin" => {:ok, [berlin]}})

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1, 10000 Berlin, DE"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: []
             )

    assert anchor.place.name == "Berlin"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, "Exampleweg 1, 10000 Berlin", "DE"}
  end

  test "postcode and locality must describe the same area" do
    springfield =
      berlin_place("springfield")
      |> Map.merge(%{
        name: "Springfield",
        display_name: "Springfield, Illinois",
        country_code: "US",
        latitude: 39.80172,
        longitude: -89.64371
      })

    washington =
      berlin_place("sample-us-city")
      |> Map.merge(%{
        name: "Washington D.C.",
        display_name: "Washington D.C., United States",
        country_code: "US",
        latitude: 38.89511,
        longitude: -77.03637
      })

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Example Street 1, Washington, IL 62704, US"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode:
                 tracking_geocoder(%{
                   "62704" => {:ok, [springfield]},
                   "Washington" => {:ok, [washington]}
                 }),
               normalize_city: fn _input ->
                 send(self(), :unexpected_normalizer)
                 {:ok, %{city: "Washington", country_code: "US"}}
               end,
               travel_calendars: []
             )

    assert reason =~ "postcode and locality do not agree"
    refute reason =~ "Example Street"
    assert_received {:geocode, "62704", "US"}
    assert_received {:geocode, "Washington", "US"}
    refute_received :unexpected_normalizer
  end

  test "fuzzy locality candidates cannot self-corroborate a wrong postcode" do
    washington =
      berlin_place("washington-dc")
      |> Map.merge(%{
        name: "Washington D.C.",
        display_name: "Washington D.C., United States",
        country_code: "US",
        latitude: 38.89511,
        longitude: -77.03637
      })

    macomb =
      berlin_place("macomb")
      |> Map.merge(%{
        name: "Macomb",
        display_name: "Macomb, Illinois, United States",
        country_code: "US",
        latitude: 40.45921,
        longitude: -90.6718
      })

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Example Street 1, Washington, IL 61455, US"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode:
                 tracking_geocoder(%{
                   "61455" => {:ok, [macomb]},
                   "Washington" => {:ok, [washington, macomb]}
                 }),
               travel_calendars: []
             )

    assert reason =~ "postcode and locality do not agree"
    refute reason =~ "Example Street"
    assert_received {:geocode, "61455", "US"}
    assert_received {:geocode, "Washington", "US"}
  end

  test "an unresolved street location keeps precise address and event identifiers out of errors" do
    geocode = tracking_geocoder(%{})

    event =
      event(%{
        "uid" => "11111111-2222-3333-4444-555555555555",
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1 10000 Berlin, DE"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: []
             )

    assert reason =~ "Berlin"
    assert reason =~ "calendar event"
    refute reason =~ "Exampleweg"
    refute reason =~ "11111111"
    assert_received {:geocode, "Berlin", "DE"}
    assert_received {:geocode, "10000", "DE"}
    refute_received {:geocode, "Exampleweg 1 10000 Berlin", "DE"}
  end

  test "postal fallback does not mask a geocoder outage" do
    geocode = tracking_geocoder(%{"10000" => {:error, "temporary provider outage"}})

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1 10000 Berlin, DE"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               normalize_city: fn _input ->
                 send(self(), :unexpected_normalizer)
                 :skip
               end,
               travel_calendars: []
             )

    assert reason =~ "temporary provider outage"
    assert_received {:geocode, "10000", "DE"}
    refute_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, "Exampleweg 1 10000 Berlin", "DE"}
    refute_received :unexpected_normalizer
  end

  test "postal addresses without country context fail closed before geocoding" do
    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1 12345 Neustadt"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocoder(),
               travel_calendars: []
             )

    assert reason =~ "requires a country code"
    refute_received {:geocode, _, _}
  end

  test "a bare postcode without country context fails before geocoding" do
    event = event(%{"summary" => "Hotel stay", "location" => "10000"})

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocoder(),
               travel_calendars: []
             )

    assert reason =~ "cannot be safely reduced"
    refute_received {:geocode, _, _}
  end

  test "a country-constrained bare postcode uses unique-only geocoding" do
    event = event(%{"summary" => "Hotel stay", "location" => "10000, DE"})

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{"10000" => {:ok, [berlin_place("berlin")]}}),
               travel_calendars: []
             )

    assert anchor.place.name == "Berlin"
    assert_received {:geocode, "10000", "DE"}
  end

  test "country-constrained locality fallback rejects results from another country" do
    wrong_country =
      berlin_place("berlin-us")
      |> Map.put(:country_code, "US")

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1 10000 Berlin, DE"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{"Berlin" => {:ok, [wrong_country]}}),
               travel_calendars: []
             )

    assert reason =~ "invalid places"
    refute reason =~ "Exampleweg"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Berlin", "DE"}
  end

  test "country-constrained map responses reject a different country" do
    event = event(%{"summary" => "Hotel stay", "location" => "Vienna, AT"})

    geocode = fn query, country_code ->
      send(self(), {:geocode, query, country_code})
      {:ok, berlin_place("berlin")}
    end

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: []
             )

    assert reason =~ "invalid place"
    assert_received {:geocode, "Vienna", "AT"}
  end

  test "country-constrained address localities fail closed when multiple places remain" do
    first =
      berlin_place("neustadt-one")
      |> Map.merge(%{name: "Neustadt", display_name: "Neustadt One", latitude: 50.0})

    second =
      berlin_place("neustadt-two")
      |> Map.merge(%{name: "Neustadt", display_name: "Neustadt Two", latitude: 51.0})

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1 12345 Neustadt, DE"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: tracking_geocoder(%{"Neustadt" => {:ok, [first, second]}}),
               travel_calendars: []
             )

    assert reason =~ "ambiguous geocoding matches"
    assert_received {:geocode, "12345", "DE"}
    assert_received {:geocode, "Neustadt", "DE"}
  end

  test "comma-separated US addresses use the city rather than the street number" do
    sample_city =
      berlin_place("washington")
      |> Map.merge(%{
        name: "Sample City",
        display_name: "Sample City, ZZ",
        country_code: "US",
        latitude: 10.43,
        longitude: -20.87,
        timezone: "Etc/UTC"
      })

    geocode =
      tracking_geocoder(%{
        "99999" => {:ok, [sample_city]},
        "Sample City" => {:ok, [sample_city]}
      })

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "1600 Example Avenue NW, Sample City, ZZ 99999, US"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: []
             )

    assert anchor.place.name == "Sample City"
    assert_received {:geocode, "99999", "US"}
    assert_received {:geocode, "Sample City", "US"}
    refute_received {:geocode, "Example Avenue NW", "US"}
    refute_received {:geocode, "1600 Example Avenue NW", "US"}
  end

  test "a US street number without a postcode is never treated as a postcode" do
    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "1600 Example Avenue, Sample City, US"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocoder(),
               travel_calendars: []
             )

    assert reason =~ "cannot be safely reduced"
    refute_received {:geocode, _, _}
  end

  test "a number-first single-component location is never treated as postcode plus locality" do
    event = event(%{"summary" => "Hotel stay", "location" => "1600 Example Avenue, US"})

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocoder(),
               travel_calendars: []
             )

    assert reason =~ "cannot be safely reduced"
    refute reason =~ "Example Avenue"
    refute_received {:geocode, _, _}
  end

  test "a short digit-bearing address fails locally without disclosure" do
    event = event(%{"summary" => "Hotel stay", "location" => "5 Example Road, US"})

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocoder(),
               travel_calendars: []
             )

    assert reason =~ "cannot be safely reduced"
    refute reason =~ "Example Road"
    refute_received {:geocode, _, _}
  end

  test "multiline postal locations are normalized without sending the street" do
    geocode = tracking_geocoder(%{"Berlin" => {:ok, [berlin_place("berlin")]}})

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Exampleweg 1\n10000 Berlin"
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: [],
               home_place: %{canonical_label: "Berlin, Germany", country_code: "DE"}
             )

    assert anchor.place.name == "Berlin"
    assert_received {:geocode, "10000", "DE"}
    assert_received {:geocode, "Berlin", "DE"}
    refute_received {:geocode, "Exampleweg 1\n10000 Berlin", nil}
  end

  test "unrecognized alphanumeric postal addresses fail locally without disclosing the street" do
    geocode = geocoder()

    event =
      event(%{
        "summary" => "Hotel stay",
        "location" => "Example Road 10 SW1A 2AA London"
      })

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: []
             )

    assert reason =~ "cannot be safely reduced"
    refute reason =~ "Example Road"
    refute_received {:geocode, _, _}
  end

  test "mixed attendee participation is conservatively ignored without owner identity" do
    geocode = geocoder()

    event =
      event(%{
        "summary" => "Zug nach Vienna",
        "attendee_partstats" => ["DECLINED", "ACCEPTED"]
      })

    assert [] = LocationResolver.resolve([event], geocode: geocode, travel_calendars: [])
    refute_received {:geocode, _, _}
  end

  test "strict resolution surfaces a failed strong destination lookup" do
    event = event(%{"summary" => "Berlin → Vienna"})
    geocode = fn _query, _country_code -> {:error, "temporary provider outage"} end

    assert {:error, reason} =
             LocationResolver.resolve_strict([event],
               geocode: geocode,
               travel_calendars: []
             )

    assert reason =~ "geocoding failed"
    assert reason =~ "temporary provider outage"

    # The compatibility helper stays list-shaped for callers that only want
    # best-effort extraction; destructive reconciliation uses resolve_strict/2.
    assert [] = LocationResolver.resolve([event], geocode: geocode, travel_calendars: [])
  end

  test "an all-day route starts at local midnight rather than its exclusive end" do
    event =
      event(%{
        "summary" => "Berlin → Vienna",
        "start" => "2000-01-07T00:00:00Z",
        "end" => "2000-01-08T00:00:00Z",
        "all_day" => true
      })

    assert {:ok, [anchor]} =
             LocationResolver.resolve_strict([event],
               geocode: geocoder(),
               travel_calendars: []
             )

    assert anchor.effective_at == ~U[2000-01-06 23:00:00Z]
  end

  defp event(overrides) do
    Map.merge(
      %{
        "uid" => "event-1",
        "href" => "/cal/event-1.ics",
        "etag" => "etag-1",
        "summary" => "",
        "start" => "2000-01-07T07:00:00Z",
        "end" => "2000-01-07T11:00:00Z",
        "location" => nil,
        "description" => nil,
        "all_day" => false,
        "status" => nil,
        "transp" => nil,
        "start_tzid" => nil,
        "calendar" => "Work",
        "geo" => nil,
        "attendee_partstats" => nil
      },
      overrides
    )
  end

  defp geocoder do
    owner = self()

    fn query, country_code ->
      send(owner, {:geocode, query, country_code})

      {:ok,
       [
         %{
           provider: "open_meteo",
           provider_id: String.downcase(query),
           name: query,
           display_name: query,
           country_code: country_code,
           latitude: latitude(query),
           longitude: longitude(query),
           timezone: timezone(query)
         }
       ]}
    end
  end

  defp latitude("Vienna"), do: 48.2082
  defp latitude("Berlin"), do: 52.52
  defp latitude("Prague"), do: 50.0755
  defp latitude("Wien"), do: 48.2082
  defp latitude(_query), do: 1.0

  defp longitude("Vienna"), do: 16.3738
  defp longitude("Berlin"), do: 13.405
  defp longitude("Prague"), do: 14.4378
  defp longitude("Wien"), do: 16.3738
  defp longitude(_query), do: 1.0

  defp timezone("Vienna"), do: "Europe/Vienna"
  defp timezone("Berlin"), do: "Europe/Berlin"
  defp timezone("Prague"), do: "Europe/Prague"
  defp timezone("Wien"), do: "Europe/Vienna"
  defp timezone(_query), do: "Etc/UTC"

  defp berlin_place(id) do
    %{
      provider: "open_meteo",
      provider_id: id,
      name: "Berlin",
      display_name: "Berlin, Germany",
      country_code: "DE",
      latitude: 52.52,
      longitude: 13.405,
      timezone: "Europe/Berlin"
    }
  end

  defp sample_place(id) do
    %{
      provider: "open_meteo",
      provider_id: id,
      name: "Sample City",
      display_name: "Sample City, Sample Region",
      country_code: "XB",
      latitude: 10.43,
      longitude: -20.87,
      timezone: "Etc/UTC"
    }
  end

  defp tracking_geocoder(responses) do
    owner = self()

    fn query, country_code ->
      send(owner, {:geocode, query, country_code})
      Map.get(responses, query, {:ok, []})
    end
  end

  defp tracking_geo_geocoder(responses) do
    owner = self()

    fn query, country_code ->
      send(owner, {:geocode_geo, query, country_code})
      Map.get(responses, query, {:ok, []})
    end
  end
end
