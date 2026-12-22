defmodule Mcp.Cron.Expr do
  @moduledoc """
  Self-contained 5-field cron parser + timezone-aware next-run computation
  (ported from the earlier TypeScript server's `cron.ts`). Standard `minute hour day-of-month month
  day-of-week`; supports `*`, lists (`1,2,3`), ranges (`1-5`), steps (`*/5`,
  `10-30/5`). Day-of-week is `0-6` (Sunday = 0; `7` also accepted). Timezone
  evaluation uses the configured `tz` database (DST-correct), not naive UTC.
  """

  @ranges %{minute: {0, 59}, hour: {0, 23}, dom: {1, 31}, month: {1, 12}, dow: {0, 6}}
  @max_minutes 366 * 2 * 24 * 60

  @type fields :: %{
          minute: MapSet.t(),
          hour: MapSet.t(),
          dom: MapSet.t(),
          month: MapSet.t(),
          dow: MapSet.t()
        }

  @doc "Parse a 5-field cron expression into per-field value sets. Raises on invalid input."
  @spec parse_cron(String.t()) :: fields()
  def parse_cron(expr) do
    parts = expr |> String.trim() |> String.split(~r/\s+/, trim: true)

    if length(parts) != 5 do
      raise ArgumentError,
            "Cron expression must have exactly 5 fields, got #{length(parts)}: \"#{expr}\""
    end

    [m, h, dom, mon, dow] = parts

    %{
      minute: parse_field(m, :minute),
      hour: parse_field(h, :hour),
      dom: parse_field(dom, :dom),
      month: parse_field(mon, :month),
      dow: parse_field(dow, :dow)
    }
  end

  defp parse_field(field, key) do
    {lo, hi} = @ranges[key]

    set =
      field
      |> String.split(",")
      |> Enum.reduce(MapSet.new(), fn part, acc ->
        {body, step} = split_step(part, field)
        {start, stop} = bounds(body, key, lo, hi, field)

        if start < lo or stop > hi or start > stop do
          raise ArgumentError, "Cron field \"#{field}\" out of range [#{lo}-#{hi}]"
        end

        Enum.reduce(
          Stream.iterate(start, &(&1 + step)) |> Stream.take_while(&(&1 <= stop)),
          acc,
          &MapSet.put(&2, &1)
        )
      end)

    if MapSet.size(set) == 0, do: raise(ArgumentError, "Empty cron field \"#{field}\"")
    set
  end

  defp split_step(part, field) do
    case String.split(part, "/", parts: 2) do
      [body] ->
        {body, 1}

      [body, step_s] ->
        case Integer.parse(step_s) do
          {step, ""} when step > 0 -> {body, step}
          _ -> raise ArgumentError, "Invalid step in cron field \"#{field}\""
        end
    end
  end

  defp bounds(body, key, lo, hi, _field) when body in ["*", ""],
    do: {lo, hi} |> normalize_dow(key)

  defp bounds(body, key, _lo, _hi, field) do
    case String.split(body, "-", parts: 2) do
      [a, b] -> {to_int(a, field), to_int(b, field)} |> normalize_dow(key)
      [single] -> {to_int(single, field), to_int(single, field)} |> normalize_dow(key)
    end
  end

  # dow: accept 7 as Sunday (normalize to 0).
  defp normalize_dow({a, b}, :dow), do: {if(a == 7, do: 0, else: a), if(b == 7, do: 0, else: b)}
  defp normalize_dow(pair, _key), do: pair

  defp to_int(s, field) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> raise ArgumentError, "Invalid value in cron field \"#{field}\""
    end
  end

  @doc "True if `tz` is a valid IANA timezone in the configured tz database."
  @spec valid_timezone?(String.t()) :: boolean()
  def valid_timezone?(tz) when is_binary(tz),
    do: match?({:ok, _}, DateTime.shift_zone(~U[2000-01-01 00:00:00Z], tz))

  def valid_timezone?(_), do: false

  @doc """
  First UTC instant at or after `from` (whole-minute aligned) whose wall clock in
  `tz` matches the expression. Iterates minute-by-minute; caps at ~2 years to
  bail on impossible expressions. Returns a `DateTime` (UTC) or nil.
  """
  @spec next_run(String.t(), String.t(), DateTime.t()) :: DateTime.t() | nil
  def next_run(expr, tz, %DateTime{} = from) do
    fields = parse_cron(expr)
    unless valid_timezone?(tz), do: raise(ArgumentError, "Invalid IANA timezone: #{tz}")

    # ceil `from` to the next whole minute
    start_unix = div(DateTime.to_unix(from) + 59, 60) * 60

    Enum.reduce_while(0..(@max_minutes - 1), nil, fn i, _acc ->
      candidate = DateTime.from_unix!(start_unix + i * 60)
      local = DateTime.shift_zone!(candidate, tz)

      if matches?(fields, local), do: {:halt, candidate}, else: {:cont, nil}
    end)
  end

  defp matches?(fields, %DateTime{} = local) do
    cond do
      not MapSet.member?(fields.minute, local.minute) -> false
      not MapSet.member?(fields.hour, local.hour) -> false
      not MapSet.member?(fields.month, local.month) -> false
      true -> dom_dow_match?(fields, local)
    end
  end

  # Standard cron DOM/DOW semantics: if BOTH are restricted, a match on EITHER
  # counts; if only one is restricted, it must match.
  defp dom_dow_match?(fields, local) do
    {dom_lo, dom_hi} = @ranges.dom
    {dow_lo, dow_hi} = @ranges.dow
    dom_restricted = MapSet.size(fields.dom) != dom_hi - dom_lo + 1
    dow_restricted = MapSet.size(fields.dow) != dow_hi - dow_lo + 1
    # Elixir day_of_week is 1=Mon..7=Sun; cron is 0=Sun..6=Sat.
    dow = rem(Date.day_of_week(DateTime.to_date(local)), 7)
    dom_ok = MapSet.member?(fields.dom, local.day)
    dow_ok = MapSet.member?(fields.dow, dow)

    if dom_restricted and dow_restricted do
      dom_ok or dow_ok
    else
      dom_ok and dow_ok
    end
  end
end
