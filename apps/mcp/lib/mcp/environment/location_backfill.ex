defmodule Mcp.Environment.LocationBackfill do
  @moduledoc """
  Fills the hourly location timeline over historical calendar evidence.

  The scheduled reconciliation only looks a few days back, so the timeline begins
  wherever this installation first ran it. Everything before that is unknown, and
  every consumer asking where the owner was is answered with the home place —
  which is wrong exactly for travel, and travel is the only case where the
  question matters.

  A CalDAV archive usually reaches much further back. Accommodation bookings,
  flights, and events carrying a physical address are ordinary calendar entries
  that `Sync.reconcile_locations/1` already turns into located hours. This points
  that same code at older windows, a chunk at a time.

  ## Why it walks forwards

  Chunks are reconciled oldest-first, from the floor towards the window the
  scheduled sync already covers. That ordering is load-bearing rather than
  cosmetic. `Sync` seeds each window from `latest_automatic_location_hour_before/1`,
  so a stay that began before a chunk is carried into it — which only works if
  the earlier chunk was written first.

  Walking backwards instead finalises a chunk before the evidence that belongs to
  it exists: a trip beginning before the bounded calendar lookback but continuing
  into the chunk is invisible, the chunk is written as home, and the later chunk
  that finally sees that trip cannot go back and correct it. Long trips would
  stay misdated with complete calendar data, which is the case this exists for.

  ## Why catching up is not stopping

  The handover boundary is the forecast's own lookback window, so it moves with
  the calendar. Once the cursor arrives it keeps pace, one trailing day per day.
  That is not a runaway: it is one extra read of a range the scheduled sync
  already covers, and it is the only thing that fills a gap left by an outage
  longer than `:environment_reconcile_days_back`. Pinning the boundary instead
  would leave those days permanently home-assumed, which is the exact failure
  this module exists to remove.

  ## Why there is a cursor

  Walking forwards, position cannot be read from the data: every hour written
  here is indistinguishable from one the scheduled sync wrote. `MIN(hour_at)`
  would also be dragged to any sparse old manual pin or imported observation
  rather than to the start of contiguous coverage. So the frontier is recorded
  explicitly and advances only when a chunk genuinely succeeded.

  ## What it can and cannot disturb

  `Environment.replace_automatic_location_hours/3` deletes only rows whose source
  is `calendar`, `carry_forward`, or `home`. A manually pinned hour and a recorded
  GPS observation are never touched, in any window — nothing recorded can be
  overwritten by something inferred. Reconciliation also takes the same global
  lock as the scheduled sync, so the two cannot interleave, and historical chunks
  are run with `record_status: false` so they cannot overwrite the live
  forecast's bookkeeping with an old window's outcome.
  """

  require Logger

  alias Mcp.Environment
  alias Mcp.Environment.Sync

  @state_name "location_backfill"
  @chunk_days 30

  @doc """
  Reconcile one chunk at the backfill frontier.

  Returns `{:ok, :complete}` when the frontier has reached the scheduled sync's
  window or backfilling is not configured, `{:ok, %{from: date, to: date}}` when a
  chunk was reconciled and the cursor advanced, and `{:error, reason}` otherwise.
  """
  def step(opts \\ []) do
    case floor_date() do
      {:ok, nil} ->
        {:ok, :complete}

      {:ok, floor_date} ->
        {cursor, tally, origin} = stored_state(floor_date)
        announce(origin, floor_date, cursor)
        reset!(origin, floor_date, cursor, tally)
        handover = handover_date(opts)

        if Date.compare(cursor, handover) != :lt,
          do: {:ok, :complete},
          else: reconcile_chunk(floor_date, cursor, handover, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Bounded progress for a status surface."
  def progress(opts \\ []) do
    case floor_date() do
      {:ok, nil} ->
        %{"state" => "not_configured"}

      {:ok, floor_date} ->
        {cursor, tally, origin} = stored_state(floor_date)
        handover = handover_date(opts)

        %{
          "floor" => Date.to_iso8601(floor_date),
          "cursor" => Date.to_iso8601(cursor),
          "handover" => Date.to_iso8601(handover),
          "state" =>
            if(Date.compare(cursor, handover) != :lt, do: "caught up", else: "in progress"),
          "cursor_origin" => to_string(origin),
          "fallback_chunks" => tally.count,
          "last_fallback_window" => tally.last_window,
          "last_error" => last_error()
        }

      {:error, reason} ->
        %{"state" => "invalid", "reason" => to_string(reason)}
    end
  end

  defp reconcile_chunk(floor_date, cursor, handover, opts) do
    to = cursor |> Date.add(@chunk_days - 1) |> min_date(Date.add(handover, -1))

    chunk_opts =
      opts
      |> Keyword.merge(from: cursor, to: to)
      # Not a default: `step/1` is public, and a caller passing this as true
      # would have a historical window write the live forecast's bookkeeping.
      |> Keyword.put(:record_status, false)

    case Sync.reconcile_locations(chunk_opts) do
      {:ok, %{status: :disabled}} ->
        # Environment sync is off or CalDAV is unconfigured. There is no evidence
        # to reconcile, so stop rather than writing home rows over hours that
        # already resolve to home anyway.
        {:ok, :complete}

      {:ok, %{status: :ok} = result} ->
        advance!(floor_date, to, nil, nil)
        {:ok, %{from: cursor, to: to, location_hours: result[:location_hours]}}

      {:ok, %{status: :partial} = result} ->
        if deferrable?(result) do
          # The window has fallback rows now, but the evidence that belonged in it
          # never arrived. Advancing here would leave a permanently home-assumed
          # month that nothing revisits — and a timed-out month is exactly as
          # likely to be a travel month as any other. Hold the cursor and let the
          # schedule retry.
          reason = "calendar evidence for #{cursor}..#{to} was not retrievable; window deferred"
          Logger.warning("Location backfill: " <> reason)
          defer!(floor_date, cursor, reason)

          {:error, :retryable_chunk}
        else
          # This window's calendar will not get better by asking again, so record
          # what was reconciled and move on rather than blocking the whole walk on
          # one bad month. Those hours now carry the last known place forward
          # rather than any evidence of their own, which is a claim the timeline
          # cannot support, and recording it is the only thing that distinguishes
          # it from a window that genuinely resolved.
          reason =
            "#{cursor}..#{to} had permanent calendar errors; those hours carry the previous " <>
              "place forward rather than resolving their own"

          Logger.warning("Location backfill: " <> reason)
          advance!(floor_date, to, reason, "#{cursor}..#{to}")
          {:ok, %{from: cursor, to: to, location_hours: result[:location_hours], partial: true}}
        end

      {:error, reason} ->
        # Lock contention and hard reconciliation failures land here. The cursor
        # is held, which is right, but a walk that stalls for days while writing
        # nothing anywhere reads exactly like one that finished.
        defer!(
          floor_date,
          cursor,
          "#{cursor}..#{to} could not be reconciled: #{Sync.summarize_error(reason)}"
        )

        {:error, reason}
    end
  end

  # A calendar view that came back empty is not proof that the window had no
  # calendars: discovery returning nothing is transport-shaped and transient, and
  # `retryable_error?/1` classifies the sentinel as permanent. The live forecast
  # can afford that, because it reconciles the same days again six hours later.
  # This walk never returns to the window, so finalising on that outcome
  # fabricates a month of carry-forward rows out of one hiccup.
  @incomplete_view "CalDAV returned a partial calendar view"

  defp deferrable?(%{retryable?: true}), do: true
  defp deferrable?(%{errors: errors}) when is_list(errors), do: @incomplete_view in errors
  defp deferrable?(_result), do: false

  defp advance!(floor_date, reconciled_to, error, window) do
    # `last_error` is one self-clearing slot, and the very next chunk of the same
    # worker run can clear it. The tally and the window that produced it are kept
    # in the walk's own state instead, so a fabricated month stays named until
    # the range is walked again or the tally resets.
    tally = tally(floor_date)

    tally =
      if is_nil(error),
        do: tally,
        else: %{count: tally.count + 1, last_window: window}

    attrs = %{
      cursor: encode_state(floor_date, Date.add(reconciled_to, 1), tally),
      last_error: error
    }

    # A chunk that resolved nothing is not a success, and saying so would let the
    # next clean chunk present the walk as one.
    attrs =
      if is_nil(error),
        do: Map.put(attrs, :last_success_at, Environment.now_ms()),
        else: attrs

    {:ok, _} = Environment.record_sync_state(@state_name, attrs)

    :ok
  end

  # Held rather than advanced, but still recorded: a wedged walk that writes
  # nothing anywhere is indistinguishable from a finished one, and this runs
  # unattended for days.
  defp defer!(floor_date, cursor, reason) do
    {:ok, _} =
      Environment.record_sync_state(@state_name, %{
        cursor: encode_state(floor_date, cursor, tally(floor_date)),
        last_error: reason
      })

    :ok
  end

  # The stored state carries the floor the walk is covering as well as its
  # position, because those two facts answer different questions. A cursor ahead
  # of the floor means "progressed"; a floor that no longer matches the stored
  # one means the owner asked for a different range. Without the stored floor
  # those are indistinguishable and lowering the floor to cover more history is
  # silently ignored.
  #
  # The two directions are not symmetric. Lowering the floor exposes years that
  # were never walked, and they have to be walked oldest-first for a stay to
  # carry into the chunks after it, so the walk restarts there and its tally
  # starts over with it. Raising the floor is an instruction to cover less, so
  # the walk keeps its position and only skips ahead if the new floor is past it
  # — re-reading settled years would cost days of CalDAV to reach the same rows.
  # A rewind is safe but never routine, so both kinds say so before the walk
  # spends days re-reading calendar. `:resumed` and `:fresh` are the ordinary
  # cases and stay quiet.
  defp announce(:unreadable, floor_date, _cursor) do
    Logger.warning(
      "Location backfill: stored position could not be read; restarting from #{floor_date} " <>
        "and resetting the unresolved-window count"
    )
  end

  defp announce(:restarted, floor_date, _cursor) do
    Logger.info("Location backfill: floor moved earlier; restarting from #{floor_date}")
  end

  defp announce(_origin, _floor_date, _cursor), do: :ok

  # A changed range makes the recorded error describe windows that are no longer
  # being walked, and an unreadable cursor has to be replaced with something
  # readable. `last_error` is read independently of the tally, and a walk that is
  # already caught up returns before reconciling anything, so nothing else would
  # ever clear either one.
  defp reset!(origin, floor_date, cursor, tally)
       when origin in [:skipped, :restarted, :unreadable] do
    {:ok, _} =
      Environment.record_sync_state(@state_name, %{
        cursor: encode_state(floor_date, cursor, tally),
        last_error: nil
      })

    :ok
  end

  defp reset!(_origin, _floor_date, _cursor, _tally), do: :ok

  defp stored_state(floor_date) do
    case Environment.get_sync_state(@state_name) do
      %{cursor: value} when is_binary(value) ->
        decoded_state(floor_date, value)

      _ ->
        {floor_date, empty_tally(), :fresh}
    end
  end

  defp decoded_state(floor_date, value) do
    case decode_state(value) do
      {:ok, stored_floor, stored_cursor, tally} ->
        cond do
          Date.compare(floor_date, stored_floor) == :lt ->
            {floor_date, empty_tally(), :restarted}

          # The tally describes the range being walked, and only the most recent
          # window is retained, so a changed range cannot be re-attributed —
          # a raised floor may exclude some counted windows and keep others.
          # Resetting is the only honest answer: reporting the old count would
          # name failures in years the operator just excluded.
          Date.compare(floor_date, stored_floor) == :gt ->
            {max_date(stored_cursor, floor_date), empty_tally(), :skipped}

          true ->
            {stored_cursor, tally, :resumed}
        end

      # Restarting from the floor is the safe response — every window it rewrites
      # is derived and gets rebuilt from the same evidence. Doing it silently is
      # not: the walk would present a rewind of years, and a tally reset that
      # hides fabricated windows, as an ordinary fresh start.
      :error ->
        {floor_date, empty_tally(), :unreadable}
    end
  end

  defp empty_tally, do: %{count: 0, last_window: nil}

  defp tally(floor_date), do: floor_date |> stored_state() |> elem(1)

  defp last_error do
    case Environment.get_sync_state(@state_name) do
      %{last_error: error} -> error
      _ -> nil
    end
  end

  defp encode_state(floor_date, cursor, tally) do
    Jason.encode!(%{
      "floor" => Date.to_iso8601(floor_date),
      "cursor" => Date.to_iso8601(cursor),
      "fallbacks" => tally.count,
      "last_fallback" => tally.last_window
    })
  end

  # Every field is checked for shape before use. `Date.from_iso8601/1` raises
  # rather than returning `:error` when handed a non-binary, and this is read on
  # the Console's Data Sources render path, so a cursor holding right-shaped JSON
  # with a wrong-typed field would take that page down rather than degrade.
  defp decode_state(value) do
    with {:ok, %{"floor" => floor, "cursor" => cursor} = state}
         when is_binary(floor) and is_binary(cursor) <- Jason.decode(value),
         {:ok, floor_date} <- Date.from_iso8601(floor),
         {:ok, cursor_date} <- Date.from_iso8601(cursor) do
      count = state["fallbacks"]
      window = state["last_fallback"]

      {:ok, floor_date, cursor_date,
       %{
         count: if(is_integer(count) and count >= 0, do: count, else: 0),
         last_window: if(is_binary(window), do: window, else: nil)
       }}
    else
      _ -> :error
    end
  end

  # Where the scheduled reconciliation takes over. Filling up to this boundary
  # and no further keeps the backfill out of the window the forecast owns.
  defp handover_date(opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")
    today = now |> DateTime.shift_zone!(tz) |> DateTime.to_date()

    Date.add(today, -Application.get_env(:mcp, :environment_reconcile_days_back, 7))
  end

  # Absent configuration means the backfill never runs. Reading a decade of
  # CalDAV is not a reasonable thing to begin doing unasked.
  defp floor_date do
    case Application.get_env(:mcp, :environment_location_backfill_floor) do
      nil -> {:ok, nil}
      %Date{} = date -> {:ok, date}
      value when is_binary(value) -> parse_floor(value)
      _ -> {:error, :invalid_backfill_floor}
    end
  end

  defp parse_floor(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid_backfill_floor}
    end
  end

  defp min_date(left, right), do: if(Date.compare(left, right) == :gt, do: right, else: left)

  defp max_date(left, right), do: if(Date.compare(left, right) == :lt, do: right, else: left)

  @doc false
  def chunk_days, do: @chunk_days

  @doc false
  def state_name, do: @state_name
end
