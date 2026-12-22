defmodule Mcp.Caldav.Recur do
  @moduledoc """
  Pragmatic client-side RRULE expansion, for servers that don't honor `<c:expand>`
  (such a server returns master recurring VEVENTs with the original DTSTART — e.g.
  birthdays dated 1604). Given a master start + duration + RRULE + EXDATEs and a
  query window, produce the concrete instances (as {start, end} UTC DateTimes)
  that overlap the window.

  Covered: FREQ=YEARLY|MONTHLY|WEEKLY|DAILY, INTERVAL, COUNT, UNTIL, BYDAY (weekly),
  EXDATE. It fast-forwards to the window (so 1604->2026 is a couple of steps, not
  hundreds of thousands). Uncommon parts (BYSETPOS, BYMONTHDAY ordinals, etc.) are
  not interpreted — the master's day-of-period is used.
  """
  @weekdays %{"MO" => 1, "TU" => 2, "WE" => 3, "TH" => 4, "FR" => 5, "SA" => 6, "SU" => 7}
  @cap 750

  @doc """
  Instances of a recurring event overlapping [win_start, win_end].
  `dtstart`/window are UTC DateTimes; `duration_s` is the event length in seconds.
  Returns a list of {start_dt, end_dt}.
  """
  def expand(
        %DateTime{} = dtstart,
        duration_s,
        rrule,
        exdates,
        %DateTime{} = win_start,
        %DateTime{} = win_end
      ) do
    interval = max(to_int(rrule["INTERVAL"], 1), 1)
    count = to_int(rrule["COUNT"], nil)
    until = parse_dt(rrule["UNTIL"])

    starts =
      case rrule["FREQ"] do
        "WEEKLY" -> weekly(dtstart, interval, byday(rrule["BYDAY"]), win_start, win_end)
        "DAILY" -> stepped(dtstart, win_start, win_end, count, &add(&1, :day, &2 * interval))
        "MONTHLY" -> stepped(dtstart, win_start, win_end, count, &add(&1, :month, &2 * interval))
        "YEARLY" -> stepped(dtstart, win_start, win_end, count, &add(&1, :year, &2 * interval))
        _ -> [dtstart]
      end

    ex = MapSet.new(exdates, &DateTime.to_iso8601/1)

    starts
    |> Enum.reject(fn s -> until && DateTime.compare(s, until) == :gt end)
    |> Enum.reject(fn s -> MapSet.member?(ex, DateTime.to_iso8601(s)) end)
    |> Enum.map(fn s -> {s, DateTime.add(s, duration_s, :second)} end)
    |> Enum.filter(fn {s, e} -> overlaps?(s, e, win_start, win_end) end)
    |> Enum.uniq()
  end

  # Non-BYDAY frequencies: find the occurrence index near win_start (fast-forward),
  # then walk forward while still <= win_end (or COUNT exhausted), capped.
  defp stepped(dtstart, win_start, win_end, count, step_fun) do
    k0 = fast_forward_index(dtstart, win_start, step_fun)

    Enum.reduce_while(k0..(k0 + @cap), [], fn k, acc ->
      occ = step_fun.(dtstart, k)

      cond do
        count && k >= count -> {:halt, acc}
        DateTime.compare(occ, win_end) == :gt -> {:halt, acc}
        true -> {:cont, [occ | acc]}
      end
    end)
    |> Enum.reverse()
  end

  # Estimate the first index whose occurrence reaches win_start; back off by 2 for
  # day-clamping/DST safety, never below 0.
  defp fast_forward_index(dtstart, win_start, step_fun) do
    # Probe the step size in days from the first two occurrences.
    one = step_fun.(dtstart, 1)
    span_days = max(DateTime.diff(one, dtstart, :day), 1)
    gap_days = DateTime.diff(win_start, dtstart, :day)
    if gap_days <= 0, do: 0, else: max(div(gap_days, span_days) - 2, 0)
  end

  defp weekly(dtstart, interval, days, win_start, win_end) do
    # The set of weekdays this rule fires on (default: dtstart's own weekday).
    target_dows = if days == [], do: [Date.day_of_week(DateTime.to_date(dtstart))], else: days
    # Monday of dtstart's week, the recurrence anchor.
    anchor = beginning_of_week(dtstart)
    gap_weeks = max(div(DateTime.diff(win_start, anchor, :day), 7), 0)
    k0 = max(div(gap_weeks, interval) - 1, 0)

    Enum.reduce_while(k0..(k0 + @cap), [], fn k, acc ->
      week_monday = add(anchor, :day, k * interval * 7)

      if DateTime.compare(week_monday, win_end) == :gt do
        {:halt, acc}
      else
        occ =
          for dow <- target_dows,
              cand = add(week_monday, :day, dow - 1),
              DateTime.compare(cand, dtstart) != :lt,
              do: cand

        {:cont, acc ++ occ}
      end
    end)
  end

  defp beginning_of_week(dt) do
    add(dt, :day, -(Date.day_of_week(DateTime.to_date(dt)) - 1))
  end

  defp byday(nil), do: []
  defp byday(""), do: []

  defp byday(s) do
    s
    |> String.split(",")
    # strip any leading ordinal (e.g. "2MO" -> "MO"); ordinals aren't interpreted
    |> Enum.map(&(&1 |> String.replace(~r/^[+-]?\d+/, "") |> String.upcase()))
    |> Enum.flat_map(fn d -> if v = @weekdays[d], do: [v], else: [] end)
  end

  defp overlaps?(s, e, win_start, win_end) do
    DateTime.compare(s, win_end) == :lt and DateTime.compare(e, win_start) == :gt
  end

  # ── calendar arithmetic (preserve time-of-day; clamp overflowing days) ─────────

  defp add(%DateTime{} = dt, :day, n), do: DateTime.add(dt, n * 86_400, :second)

  defp add(%DateTime{} = dt, :month, n) do
    total = dt.year * 12 + (dt.month - 1) + n
    year = div(total, 12)
    month = rem(total, 12) + 1
    put_date(dt, year, month)
  end

  defp add(%DateTime{} = dt, :year, n), do: put_date(dt, dt.year + n, dt.month)

  defp put_date(dt, year, month) do
    day = min(dt.day, :calendar.last_day_of_the_month(year, month))
    %{dt | year: year, month: month, day: day}
  end

  defp parse_dt(nil), do: nil

  defp parse_dt(value) when is_binary(value) do
    # UNTIL is typically "YYYYMMDDTHHMMSSZ" or "YYYYMMDD".
    norm =
      cond do
        String.contains?(value, "T") and String.ends_with?(value, "Z") -> value
        String.length(value) == 8 -> value <> "T000000Z"
        true -> value <> "Z"
      end

    case norm do
      <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
        _::binary>> ->
        with {yy, _} <- Integer.parse(y),
             {mm, _} <- Integer.parse(mo),
             {dd, _} <- Integer.parse(d),
             {hh, _} <- Integer.parse(h),
             {min, _} <- Integer.parse(mi),
             {ss, _} <- Integer.parse(s),
             {:ok, ndt} <- NaiveDateTime.new(yy, mm, dd, hh, min, ss) do
          DateTime.from_naive!(ndt, "Etc/UTC")
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp to_int(nil, default), do: default

  defp to_int(s, default) do
    case Integer.parse(to_string(s)) do
      {n, _} -> n
      _ -> default
    end
  end
end
