defmodule Mcp.EnvironmentCaptureTimezoneTest do
  @moduledoc """
  The timezone the environment context reports for an instant, and where it says
  that answer came from.

  The provenance is the load-bearing part. A caller records a date derived from
  this, and must be able to say which of its dates rest on recorded location and
  which rest on the home fallback — otherwise a caller that switches the home
  assumption off is quietly served it anyway.
  """

  use ExUnit.Case, async: false

  alias Mcp.Environment
  alias Mcp.Repos.Environment, as: Repo

  @hour 1_785_000_000 |> div(3600) |> Kernel.*(3600)

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  defp place!(attrs) do
    {:ok, place} =
      Environment.upsert_place(
        Map.merge(
          %{
            canonical_label: "Somewhere",
            latitude: 0.0,
            longitude: 0.0,
            timezone: "Etc/UTC",
            provider: "test",
            provider_id: "place-#{System.unique_integer([:positive])}",
            home: false
          },
          attrs
        )
      )

    place
  end

  defp location_hour!(place, source, hour \\ @hour) do
    {:ok, _} =
      Environment.upsert_location_hour(%{
        hour_at: hour,
        place_id: place.id,
        source: source,
        confidence: "high",
        manual: source == "manual"
      })
  end

  test "no timeline and no home place means no answer at all" do
    assert Environment.capture_timezone_at(@hour) == :error
  end

  test "an observed hour away from home is reported as location evidence" do
    place!(%{canonical_label: "Home", timezone: "Europe/Berlin", home: true})
    away = place!(%{canonical_label: "New York", timezone: "America/New_York"})
    location_hour!(away, "observation")

    assert Environment.capture_timezone_at(@hour) == {:ok, "America/New_York", :location}
  end

  test "an hour the timeline does not cover falls back to the home place" do
    place!(%{canonical_label: "Home", timezone: "Europe/Berlin", home: true})

    assert Environment.capture_timezone_at(@hour) == {:ok, "Europe/Berlin", :home}
  end

  test "an hour carried forward from the home fallback is still reported as home" do
    # Sync.preserve_and_extend/4 extends the previous automatic row, so once an
    # hour has fallen back to home the following hours carry that same home place
    # forward under source: "carry_forward". Keying provenance on the source
    # alone would report those as location evidence and let a home guess escape
    # a caller that switched the assumption off.
    home = place!(%{canonical_label: "Home", timezone: "Europe/Berlin", home: true})
    location_hour!(home, "carry_forward")

    assert Environment.capture_timezone_at(@hour) == {:ok, "Europe/Berlin", :home}
  end

  test "a literal home row is reported as home" do
    home = place!(%{canonical_label: "Home", timezone: "Europe/Berlin", home: true})
    location_hour!(home, "home")

    assert Environment.capture_timezone_at(@hour) == {:ok, "Europe/Berlin", :home}
  end

  test "the answer is per-hour, not carried across hours by this read" do
    place!(%{canonical_label: "Home", timezone: "Europe/Berlin", home: true})
    away = place!(%{canonical_label: "Tokyo", timezone: "Asia/Tokyo"})
    location_hour!(away, "observation")

    assert Environment.capture_timezone_at(@hour) == {:ok, "Asia/Tokyo", :location}

    # The next hour has no row of its own. This read does not extend the
    # previous one — filling gaps is the sync's job, and inventing continuity
    # here would report coverage the timeline does not have.
    assert Environment.capture_timezone_at(@hour + 3600) == {:ok, "Europe/Berlin", :home}
  end
end
