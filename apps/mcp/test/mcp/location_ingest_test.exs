defmodule Mcp.LocationIngestTest do
  use ExUnit.Case, async: false

  alias Mcp.Environment
  alias Mcp.Environment.LocationAdapters
  alias Mcp.Repos.Environment, as: Repo
  alias Mcp.TestSupport.ConfiguredLocationAdapter

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp hour!(iso) do
    iso
    |> DateTime.from_iso8601()
    |> then(fn {:ok, datetime, 0} -> DateTime.to_unix(datetime) end)
  end

  defp place(label, provider_id, overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          canonical_label: label,
          latitude: 10.1234,
          longitude: 20.5678,
          timezone: "Etc/UTC",
          provider: "open_meteo",
          provider_id: provider_id
        },
        overrides
      )

    assert {:ok, stored} = Environment.upsert_place(attrs)
    stored
  end

  defp payload(overrides \\ %{}) do
    Map.merge(
      %{
        "_type" => "location",
        "_id" => "device-event-1",
        "tid" => "x1",
        "topic" => "owntracks/example-user/example-device",
        "lat" => -12.3456,
        "lon" => 45.6789,
        "acc" => 25,
        "alt" => 171.4,
        "vel" => 12.5,
        "vac" => 4,
        "batt" => 73,
        "cog" => 91.2,
        "conn" => "w",
        "t" => "p",
        "tst" => hour!("2000-01-07T12:20:00Z") + 120
      },
      overrides
    )
  end

  defp restore_app_env(app, key) do
    previous = Application.fetch_env(app, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  test "configured location adapters are used for detect and normalize dispatch" do
    restore_app_env(:mcp, LocationAdapters)
    Application.put_env(:mcp, LocationAdapters, adapters: [ConfiguredLocationAdapter])

    assert {:ok, result} =
             Environment.ingest_location(
               %{
                 "configured_location" => true,
                 "lat" => 11.5,
                 "lon" => -22.25,
                 "tst" => hour!("2000-01-07T14:15:00Z")
               },
               received_at: hour!("2000-01-07T14:15:10Z")
             )

    assert result.observation.source == "configured-test"
    assert result.observation.source_topic == "configured/source"
    assert result.observation.tracker_id == "cfg"
    assert result.location_hour.source == "observation"
  end

  test "a provider payload is idempotent and retains exact data plus bounded raw JSON" do
    assert {:ok, first} =
             Environment.ingest_location(payload(), source_identity: ["proxy-user-a"])

    # Android's `_id` is a response-correlation token, not an event identity.
    # A proxy identity-header change must not matter when the stable payload
    # topic is present either.
    assert {:ok, second} =
             Environment.ingest_location(
               payload(%{"_id" => "different-correlation-id"}),
               source_identity: ["proxy-user-b"]
             )

    assert first.observation.event_uid == second.observation.event_uid
    refute first.replay?
    assert second.replay?
    assert first.observation.source == "owntracks"
    assert first.observation.source_topic == "owntracks/example-user/example-device"
    assert first.observation.tracker_id == "x1"
    assert first.observation.event_type == "location"
    assert first.observation.latitude == -12.3456
    assert first.observation.longitude == 45.6789
    assert first.observation.altitude_m == 171.4
    assert first.observation.velocity_kmh == 12.5
    assert first.observation.vertical_accuracy_m == 4.0
    assert first.observation.battery_percent == 73.0
    assert first.observation.course_deg == 91.2
    assert first.observation.connection == "w"
    assert first.observation.trigger == "p"
    assert Jason.decode!(first.observation.raw_payload)["_id"] == "device-event-1"
    refute first.observation.raw_payload =~ "proxy-user-a"

    assert Environment.get_location_observation(first.observation.event_uid).event_uid ==
             first.observation.event_uid

    assert Environment.get_place(first.observation.place_id).provider == "owntracks"

    row = Environment.get_location_hour(hour!("2000-01-07T12:00:00Z"))
    assert row.source == "observation"
    assert row.confidence == "high"
    assert row.evidence_uid == first.observation.event_uid

    assert length(
             Environment.list_location_hours(
               hour!("2000-01-07T12:00:00Z"),
               hour!("2000-01-07T13:00:00Z")
             )
           ) == 1
  end

  test "nearby high-precision points remain distinct observations and places" do
    assert {:ok, first} = Environment.ingest_location(payload(%{"lat" => -12.34560001}))

    assert {:ok, second} =
             Environment.ingest_location(payload(%{"_id" => "precise-2", "lat" => -12.34560002}))

    refute first.observation.event_uid == second.observation.event_uid
    refute first.observation.place_id == second.observation.place_id
    assert first.observation.latitude == -12.34560001
    assert second.observation.latitude == -12.34560002
  end

  test "a late older observation cannot replace a newer actual in the same hour" do
    hour = hour!("2000-01-07T12:00:00Z")

    assert {:ok, newer} =
             Environment.ingest_location(
               payload(%{"_id" => "newer", "lat" => 11.0, "tst" => hour + 500})
             )

    assert {:ok, older} =
             Environment.ingest_location(
               payload(%{"_id" => "older", "lat" => 9.0, "tst" => hour + 100})
             )

    refute newer.observation.event_uid == older.observation.event_uid
    assert Environment.get_location_hour(hour).place_id == newer.observation.place_id
    assert older.location_hour.place_id == newer.observation.place_id
  end

  test "oversized raw payloads fail before durable writes" do
    assert {:error, :payload_too_large} =
             Environment.ingest_location(
               payload(%{"future_data" => String.duplicate("x", 65_536)})
             )

    assert Environment.list_places() == []
  end

  test "a transition payload materializes as a provider-neutral actual" do
    assert {:ok, result} =
             Environment.ingest_location(
               payload(%{
                 "_type" => "transition",
                 "_id" => "device-transition-1",
                 "event" => "enter",
                 "desc" => "Gym",
                 "topic" => nil
               }),
               format: :owntracks,
               source_topic: "owntracks/example-user/example-device"
             )

    assert result.observation.source == "owntracks"
    assert result.observation.source_topic == "owntracks/example-user/example-device"
    assert result.observation.event_type == "transition"
    assert result.observation.transition_event == "enter"
    assert result.observation.waypoint == "Gym"
    assert result.location_hour.source == "observation"
    assert result.location_hour.reason == "Location enter transition at Gym"
  end

  test "manual overrides observations, and observations override calendar replacement" do
    automatic = place("Example City", "example-city")
    manual = place("Manual", "manual", %{latitude: 8.0, longitude: 21.0})
    h12 = hour!("2000-01-07T12:00:00Z")
    h13 = hour!("2000-01-07T13:00:00Z")

    assert {:ok, _} = Environment.ingest_location(payload())

    assert {:ok, [_stored]} =
             Environment.replace_automatic_location_hours(h12, h13, [
               %{
                 hour_at: h12,
                 place_id: automatic.id,
                 source: "calendar",
                 confidence: "high",
                 reason: "calendar prediction"
               }
             ])

    observed = Environment.get_location_hour(h12)
    assert observed.source == "observation"
    refute observed.place_id == automatic.id

    assert {:ok, 1} =
             Environment.set_manual_location(
               manual,
               DateTime.from_unix!(h12),
               DateTime.from_unix!(h13)
             )

    assert {:ok, preserved} =
             Environment.ingest_location(payload(%{"_id" => "device-event-2", "lat" => 49.0}))

    assert preserved.location_hour.source == "manual"
    assert preserved.location_hour.place_id == manual.id
  end

  test "malformed or unknown payloads fail before durable writes" do
    assert {:error, :coordinate_out_of_bounds} =
             Environment.ingest_location(payload(%{"_id" => "bad-lat", "lat" => 91.0}))

    assert {:error, :invalid_transition_event} =
             Environment.ingest_location(
               payload(%{"_type" => "transition", "_id" => "bad-transition", "event" => "arrive"})
             )

    assert {:error, :unsupported_location_format} =
             Environment.ingest_location(%{"_type" => "unknown"})

    assert {:error, :invalid_string_field} =
             Environment.ingest_location(payload(%{"topic" => %{"unexpected" => "object"}}))

    assert Environment.list_places() == []

    assert Environment.list_location_hours(
             hour!("2000-01-07T12:00:00Z"),
             hour!("2000-01-07T13:00:00Z")
           ) == []
  end
end
