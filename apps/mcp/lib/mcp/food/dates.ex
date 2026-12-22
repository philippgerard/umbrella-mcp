defmodule Mcp.Food.Dates do
  @moduledoc """
  Pure date / window helpers for the foodlog analytics + goal tools (ported from
  `tz.ts` + the date helpers in `mcp-server.ts`). All math is on `YYYY-MM-DD`
  strings in the user's local calendar; "today" resolves via `LOCAL_TZ`.
  """

  @doc "Today's local date (LOCAL_TZ) as YYYY-MM-DD."
  def today do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    case DateTime.now(tz) do
      {:ok, dt} -> dt |> DateTime.to_date() |> Date.to_iso8601()
      _ -> Date.utc_today() |> Date.to_iso8601()
    end
  end

  @doc "`date` minus `days` days (a negative `days` steps forward), as YYYY-MM-DD."
  def minus_days(date, days) when is_binary(date) do
    date |> Date.from_iso8601!() |> Date.add(-days) |> Date.to_iso8601()
  end

  @doc "Whole days from `a` to `b` (b - a). Negative if b precedes a."
  def days_between(a, b) when is_binary(a) and is_binary(b) do
    Date.diff(Date.from_iso8601!(b), Date.from_iso8601!(a))
  end

  @doc "ISO-8601 week key, e.g. `2026-W26`."
  def week_key(date) when is_binary(date) do
    {wy, wn} = date |> Date.from_iso8601!() |> Date.to_erl() |> :calendar.iso_week_number()
    "#{wy}-W#{String.pad_leading(Integer.to_string(wn), 2, "0")}"
  end

  @doc """
  Resolve a window spec to `%{start: iso, end: iso}`. Accepts a preset string
  (`7d|14d|30d|90d|mtd|ytd`) or an explicit `%{start:, end:}` map (string or atom
  keys). Unknown presets raise.
  """
  def parse_window(%{start: s, end: e}) when is_binary(s) and is_binary(e),
    do: %{start: s, end: e}

  def parse_window(%{"start" => s, "end" => e}) when is_binary(s) and is_binary(e),
    do: %{start: s, end: e}

  def parse_window(w) when is_binary(w) do
    t = today()

    case w do
      "7d" -> %{start: minus_days(t, 6), end: t}
      "14d" -> %{start: minus_days(t, 13), end: t}
      "30d" -> %{start: minus_days(t, 29), end: t}
      "90d" -> %{start: minus_days(t, 89), end: t}
      "mtd" -> %{start: String.slice(t, 0, 8) <> "01", end: t}
      "ytd" -> %{start: String.slice(t, 0, 4) <> "-01-01", end: t}
      _ -> raise ArgumentError, "Unknown window: #{w}"
    end
  end

  @doc "Inclusive list of YYYY-MM-DD dates from `start` to `finish` (empty if reversed)."
  def date_range(start, finish) when is_binary(start) and is_binary(finish) do
    s = Date.from_iso8601!(start)
    e = Date.from_iso8601!(finish)

    if Date.compare(s, e) == :gt do
      []
    else
      s |> Date.range(e) |> Enum.map(&Date.to_iso8601/1)
    end
  end

  @doc "Whole years from an ISO `YYYY-MM-DD` date of birth to today (UTC). Raises on a bad date."
  def age_from_dob(dob) when is_binary(dob) do
    case Date.from_iso8601(dob) do
      {:ok, d} ->
        today = Date.utc_today()
        age = today.year - d.year
        if {today.month, today.day} < {d.month, d.day}, do: age - 1, else: age

      _ ->
        raise ArgumentError, "invalid date_of_birth: #{dob}"
    end
  end
end
