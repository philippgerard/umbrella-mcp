defmodule Mcp.EnvironmentLocationBackfillTest do
  @moduledoc """
  Filling the location timeline over historical calendar evidence.

  The properties worth pinning are the destructive and the silent ones. This
  rewrites hours in windows the scheduled reconciliation may also have written,
  so it must be provable that it cannot reach a manual pin or a recorded
  observation, cannot claim progress it did not make, and cannot report its own
  outcome as the live forecast's.
  """

  use ExUnit.Case, async: false

  alias Mcp.Environment
  alias Mcp.Environment.LocationBackfill
  alias Mcp.Repos.Environment, as: Repo

  @floor "2026-06-01"
  @keys [
    :environment_location_backfill_floor,
    :environment_sync_enabled,
    :environment_reconcile_days_back
  ]

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Map.new(@keys, &{&1, Application.fetch_env(:mcp, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  defp place!(attrs \\ %{}) do
    {:ok, place} =
      Environment.upsert_place(
        Map.merge(
          %{
            canonical_label: "Berlin",
            latitude: 52.52,
            longitude: 13.4,
            timezone: "Europe/Berlin",
            provider: "test",
            provider_id: "p-#{System.unique_integer([:positive])}",
            home: true
          },
          attrs
        )
      )

    place
  end

  defp hour_at(date, hour \\ 0) do
    {:ok, dt} = DateTime.new(date, Time.new!(hour, 0, 0), "Etc/UTC")
    DateTime.to_unix(dt)
  end

  defp location_hour!(place, source, epoch) do
    {:ok, _} =
      Environment.upsert_location_hour(%{
        hour_at: epoch,
        place_id: place.id,
        source: source,
        confidence: "high",
        manual: source == "manual"
      })
  end

  defp empty_calendar, do: fn _range -> {:ok, %{complete?: true, events: []}} end

  # The handover boundary is derived from the wall clock, so a drain that is
  # tied to it needs a fixed one: otherwise the chunk count required to reach it
  # grows with real time and the test starts failing on a date, with no change
  # in behaviour.
  @now ~U[2026-08-05 12:00:00Z]

  defp drain!(opts \\ []) do
    Enum.reduce_while(1..40, :running, fn _step, _acc ->
      case LocationBackfill.step(
             Keyword.merge([force: true, calendar: empty_calendar(), now: @now], opts)
           ) do
        {:ok, :complete} -> {:halt, :complete}
        _other -> {:cont, :running}
      end
    end)
  end

  defp configure!(floor \\ @floor) do
    Application.put_env(:mcp, :environment_location_backfill_floor, floor)
    Application.put_env(:mcp, :environment_sync_enabled, true)
    Application.put_env(:mcp, :environment_reconcile_days_back, 7)
  end

  # The stored cursor is opaque state carrying the floor too, so read the
  # position through the module rather than assuming its encoding.
  defp cursor, do: LocationBackfill.progress()["cursor"]

  test "does nothing at all unless a floor is configured" do
    Application.delete_env(:mcp, :environment_location_backfill_floor)

    assert LocationBackfill.step() == {:ok, :complete}
    assert LocationBackfill.progress()["state"] == "not_configured"
  end

  test "an invalid floor is reported rather than silently ignored" do
    Application.put_env(:mcp, :environment_location_backfill_floor, "not-a-date")

    assert LocationBackfill.step() == {:error, :invalid_backfill_floor}
    assert LocationBackfill.progress()["state"] == "invalid"
  end

  test "a floor inside the scheduled window is already complete" do
    configure!(Date.utc_today() |> Date.to_iso8601())

    assert LocationBackfill.step() == {:ok, :complete}
    assert LocationBackfill.progress()["state"] == "caught up"
  end

  test "the first chunk starts at the floor and walks forwards" do
    configure!()
    place!()

    assert {:ok, %{from: from, to: to}} =
             LocationBackfill.step(force: true, calendar: empty_calendar())

    assert Date.to_iso8601(from) == @floor
    assert Date.compare(to, from) == :gt

    # Forwards means the next chunk begins after this one, so a stay carried
    # into a later window was written before that window is reconciled.
    assert cursor() == Date.to_iso8601(Date.add(to, 1))
  end

  test "successive chunks are contiguous and never revisit a settled day" do
    configure!()
    place!()

    assert {:ok, %{to: first_to}} =
             LocationBackfill.step(force: true, calendar: empty_calendar())

    assert {:ok, %{from: second_from}} =
             LocationBackfill.step(force: true, calendar: empty_calendar())

    assert Date.diff(second_from, first_to) == 1
  end

  test "the walk stops at the handover boundary and never enters the forecast window" do
    configure!()
    place!()
    handover = Date.add(DateTime.to_date(@now), -7)

    assert drain!() == :complete

    progress = LocationBackfill.progress(now: @now)
    assert progress["state"] == "caught up"
    assert Date.compare(Date.from_iso8601!(progress["cursor"]), handover) != :lt

    # And the final chunk stopped short of the window the scheduled sync owns.
    assert LocationBackfill.step(force: true, calendar: empty_calendar(), now: @now) ==
             {:ok, :complete}
  end

  test "a retryable partial holds the cursor so the window is tried again" do
    configure!()
    place!()

    # A CalDAV result that is incomplete for a transient reason leaves fallback
    # rows behind. Advancing past it would strand a permanently home-assumed
    # month, and a timed-out month is as likely to be a travel month as any.
    incomplete = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [
           %{status: :error, error: "CalDAV GET https://dav.example.test/cal/ failed: 503"}
         ]
       }}
    end

    assert {:error, :retryable_chunk} =
             LocationBackfill.step(force: true, calendar: incomplete)

    # The window is recorded as deferred, but the position must not move.
    assert cursor() == @floor

    # The same window is attempted again rather than skipped.
    assert {:ok, %{from: from}} =
             LocationBackfill.step(force: true, calendar: empty_calendar())

    assert Date.to_iso8601(from) == @floor
  end

  test "lowering the floor restarts the walk over the newly included history" do
    configure!()
    place!()

    # Prove it on a short range first, which is the obvious way to adopt this.
    assert drain!() == :complete
    assert LocationBackfill.progress(now: @now)["state"] == "caught up"

    # Then extend it. Treating a settled cursor as authoritative regardless of
    # the floor would silently ignore this and keep reporting complete, leaving
    # the requested decade uncovered with no signal at all.
    Application.put_env(:mcp, :environment_location_backfill_floor, "2026-01-01")

    progress = LocationBackfill.progress(now: @now)
    assert progress["cursor"] == "2026-01-01"
    assert progress["state"] == "in progress"

    assert {:ok, %{from: from}} =
             LocationBackfill.step(force: true, calendar: empty_calendar(), now: @now)

    assert Date.to_iso8601(from) == "2026-01-01"
  end

  test "raising the floor behind the cursor does not rewind the walk" do
    configure!("2026-01-01")
    place!()

    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())
    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())
    assert cursor() == "2026-03-02"

    # Trimming the range is an instruction to cover less, never to re-read what
    # is already settled. Rewinding here would re-reconcile every chunk between
    # the new floor and the cursor — days of CalDAV to arrive at the same rows.
    Application.put_env(:mcp, :environment_location_backfill_floor, "2026-02-01")

    assert cursor() == "2026-03-02"
  end

  test "raising the floor past the cursor skips ahead" do
    configure!()
    place!()

    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())

    Application.put_env(:mcp, :environment_location_backfill_floor, "2026-07-15")

    assert cursor() == "2026-07-15"
  end

  test "a permanently failed chunk records why, rather than advancing in silence" do
    configure!()
    place!()

    permanent = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [%{status: :error, error: "CalDAV calendar parse failed"}]
       }}
    end

    assert {:ok, %{partial: true}} = LocationBackfill.step(force: true, calendar: permanent)

    # The window now carries the previous place forward rather than resolving
    # its own. Advancing past that without recording it makes a fabricated month
    # indistinguishable from a resolved one.
    state = Environment.get_sync_state(LocationBackfill.state_name())
    assert state.last_error =~ "permanent calendar errors"
    assert LocationBackfill.progress()["last_error"] =~ "carry the previous place forward"

    # A chunk that resolved nothing is not a success, and saying so would let the
    # next clean chunk present the walk as one.
    assert state.last_success_at == nil
    assert LocationBackfill.progress()["fallback_chunks"] == 1
  end

  test "a fabricated window stays counted after later chunks succeed" do
    configure!()
    place!()

    permanent = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [%{status: :error, error: "CalDAV calendar parse failed"}]
       }}
    end

    assert {:ok, %{partial: true}} = LocationBackfill.step(force: true, calendar: permanent)
    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())

    # `last_error` is one self-clearing slot: the clean chunk wipes it. Without a
    # tally, a walk of a hundred chunks reports a handful of fabricated months as
    # a clean run — the one outcome that must never look like success.
    progress = LocationBackfill.progress()
    assert progress["last_error"] == nil
    assert progress["fallback_chunks"] == 1

    # The tally alone says a month was fabricated without saying which. The
    # window has to outlive the success that clears `last_error`, since that can
    # be the very next step of the same worker run.
    assert progress["last_fallback_window"] == "2026-06-01..2026-06-30"
  end

  test "restarting at a lower floor starts the fabricated-window tally over" do
    configure!()
    place!()

    permanent = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [%{status: :error, error: "CalDAV calendar parse failed"}]
       }}
    end

    assert {:ok, %{partial: true}} = LocationBackfill.step(force: true, calendar: permanent)
    assert LocationBackfill.progress()["fallback_chunks"] == 1

    # The restarted walk re-reconciles those windows, so carrying the old count
    # would report failures that a later run may well have resolved.
    Application.put_env(:mcp, :environment_location_backfill_floor, "2026-01-01")

    assert LocationBackfill.progress()["fallback_chunks"] == 0
  end

  test "a deferred chunk is recorded so a wedged walk is visible" do
    configure!()
    place!()

    retryable = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [
           %{status: :error, error: "CalDAV GET https://dav.example.test/cal/ failed: 503"}
         ]
       }}
    end

    assert {:error, :retryable_chunk} = LocationBackfill.step(force: true, calendar: retryable)

    # Held, not advanced — but a walk that stalls for days while writing nothing
    # anywhere is indistinguishable from one that finished.
    assert LocationBackfill.progress()["last_error"] =~ "not retrievable"
    assert LocationBackfill.progress()["cursor"] == @floor
  end

  test "losing the lock to the live forecast is not recorded as a forecast failure" do
    configure!()
    place!()

    {:ok, _} =
      Environment.record_sync_state(:location, %{
        last_error: nil,
        last_row_count: 24
      })

    # The scheduled forecast holds the shared lock. That is a reason for this
    # chunk to give up, not a reason to mark a sync that is running fine as
    # failed.
    assert {:error, _reason} =
             LocationBackfill.step(
               force: true,
               calendar: empty_calendar(),
               lock_trans: fn _id, _fun -> :aborted end
             )

    assert %{last_error: nil} = Environment.get_sync_state(:location)
    assert cursor() == @floor
  end

  test "a cursor holding wrong-typed JSON degrades rather than crashing the status card" do
    configure!()
    place!()

    # Right-shaped JSON with a wrong-typed field. `Date.from_iso8601/1` raises
    # rather than returning :error when handed a non-binary, and this is read on
    # the Console's Data Sources render path.
    {:ok, _} =
      Environment.record_sync_state(LocationBackfill.state_name(), %{
        cursor: ~s({"floor":5,"cursor":"2026-06-15","fallbacks":1})
      })

    progress = LocationBackfill.progress()
    assert progress["cursor"] == @floor
    assert progress["cursor_origin"] == "unreadable"
  end

  test "an unreadable cursor restarts the walk loudly, not silently" do
    configure!()
    place!()

    # Get real progress and a real tally on the board first.
    permanent = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [%{status: :error, error: "CalDAV calendar parse failed"}]
       }}
    end

    assert {:ok, %{partial: true}} = LocationBackfill.step(force: true, calendar: permanent)
    assert LocationBackfill.progress()["fallback_chunks"] == 1

    {:ok, _} =
      Environment.record_sync_state(LocationBackfill.state_name(), %{cursor: "corrupted"})

    # Restarting is the safe response — every window it rewrites is derived. But
    # a rewind of the position and a reset of the fabricated-window tally must
    # not present itself as an ordinary fresh start.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())
      end)

    assert log =~ "stored position could not be read"
    assert log =~ "resetting the unresolved-window count"
  end

  test "a chunk that fails outright is recorded, not merely retried" do
    configure!()
    place!()

    # Lock contention and hard reconciliation failures hold the cursor, which is
    # right. Writing nothing anywhere is not: a walk stalled for days looks
    # exactly like one that finished.
    assert {:error, _reason} =
             LocationBackfill.step(
               force: true,
               calendar: empty_calendar(),
               lock_trans: fn _id, _fun -> :aborted end
             )

    assert LocationBackfill.progress()["last_error"] =~ "could not be reconciled"
    assert cursor() == @floor
  end

  test "an empty calendar view is deferred, not finalized as a permanent failure" do
    configure!()
    place!()

    # CalDAV discovery returning zero calendars produces a partial with no
    # per-calendar errors, which the shared classifier calls permanent. The live
    # forecast can live with that because it reconciles the same days again six
    # hours later; this walk never returns to the window.
    empty_view = fn _range ->
      {:ok, %{complete?: false, events: [], calendar_results: []}}
    end

    assert {:error, :retryable_chunk} = LocationBackfill.step(force: true, calendar: empty_view)

    assert cursor() == @floor
    assert LocationBackfill.progress()["fallback_chunks"] == 0
  end

  test "a hard failure is recorded through the privacy-safe summary, not raw" do
    configure!()
    place!()

    # Raw reasons quote calendar content and provider responses. This value is
    # persisted and then rendered on the Console card, so it has to come through
    # the same allowlist the forecast diagnostics use.
    leaky = fn _id, _fun ->
      {:error, "CalDAV GET https://dav.private.example/cal/hotel-example/ failed: 500"}
    end

    assert {:error, _reason} =
             LocationBackfill.step(
               force: true,
               calendar: empty_calendar(),
               lock_trans: leaky
             )

    error = LocationBackfill.progress()["last_error"]
    assert error =~ "could not be reconciled"
    refute error =~ "dav.private.example"
    refute error =~ "hotel-example"
  end

  test "changing the range clears an error describing windows no longer walked" do
    configure!()
    place!()

    retryable = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [
           %{status: :error, error: "CalDAV GET https://dav.example.test/cal/ failed: 503"}
         ]
       }}
    end

    assert {:error, :retryable_chunk} = LocationBackfill.step(force: true, calendar: retryable)
    assert LocationBackfill.progress()["last_error"] =~ "not retrievable"

    # The new floor is past the handover, so the walk is done and never
    # reconciles again — nothing else would ever clear this.
    Application.put_env(:mcp, :environment_location_backfill_floor, "2027-01-01")

    assert LocationBackfill.step(force: true, calendar: empty_calendar(), now: @now) ==
             {:ok, :complete}

    assert LocationBackfill.progress(now: @now)["last_error"] == nil
  end

  test "a raised floor behind the cursor still drops a tally it cannot re-attribute" do
    configure!()
    place!()

    permanent = fn _range ->
      {:ok,
       %{
         complete?: false,
         events: [],
         calendar_results: [%{status: :error, error: "CalDAV calendar parse failed"}]
       }}
    end

    assert {:ok, %{partial: true}} = LocationBackfill.step(force: true, calendar: permanent)
    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())
    assert LocationBackfill.progress()["fallback_chunks"] == 1
    settled = cursor()

    # The new floor is past the counted window but still behind the cursor. Only
    # the most recent window is retained, so a changed range cannot be
    # re-attributed — keeping the count would name a failure in a month the
    # operator just excluded.
    Application.put_env(:mcp, :environment_location_backfill_floor, "2026-06-20")

    progress = LocationBackfill.progress()
    assert progress["fallback_chunks"] == 0
    assert progress["last_fallback_window"] == nil

    # And the position is kept: trimming the range never re-reads settled months.
    assert progress["cursor"] == settled
  end

  test "an unreadable cursor is repaired even when the walk is already caught up" do
    configure!()
    place!()

    {:ok, _} =
      Environment.record_sync_state(LocationBackfill.state_name(), %{cursor: "corrupted"})

    # Caught up, so no chunk runs and nothing downstream would ever replace the
    # unreadable value. Left alone it warns on every cron run forever and the
    # card reports a corrupt cursor that the module claims to have recovered.
    Application.put_env(:mcp, :environment_location_backfill_floor, "2027-01-01")

    assert LocationBackfill.step(force: true, calendar: empty_calendar(), now: @now) ==
             {:ok, :complete}

    assert LocationBackfill.progress(now: @now)["cursor_origin"] == "resumed"
  end

  test "a manual pin and a recorded observation survive a reconciled window" do
    configure!()
    home = place!()
    away = place!(%{canonical_label: "Rome", timezone: "Europe/Rome", home: false})

    pinned = hour_at(~D[2026-06-10], 3)
    observed = hour_at(~D[2026-06-10], 4)

    location_hour!(away, "manual", pinned)
    location_hour!(away, "observation", observed)
    location_hour!(home, "carry_forward", hour_at(~D[2026-06-11]))

    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())

    # Both are inside the reconciled window and both are evidence, not
    # derivation. Nothing recorded may be overwritten by something inferred.
    assert %{source: "manual", place_id: pinned_place} = Environment.get_location_hour(pinned)
    assert pinned_place == away.id

    assert %{source: "observation", place_id: observed_place} =
             Environment.get_location_hour(observed)

    assert observed_place == away.id
  end

  test "a historical chunk does not overwrite the live forecast's bookkeeping" do
    configure!()
    place!()

    {:ok, _} =
      Environment.record_sync_state(:location, %{
        last_error: "current forecast failure",
        last_row_count: 0
      })

    assert {:ok, _} = LocationBackfill.step(force: true, calendar: empty_calendar())

    # An old window's outcome must not be reported as the current forecast's;
    # otherwise a live failure is hidden or a stale one invented.
    assert %{last_error: "current forecast failure"} = Environment.get_sync_state(:location)
  end
end
