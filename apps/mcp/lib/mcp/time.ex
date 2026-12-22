defmodule Mcp.Time do
  @moduledoc """
  Timezone-aware clock helpers (ported from the earlier TypeScript server). Zone-local "now" and
  HH:MM conversion between IANA zones, each reporting the offset-bearing ISO
  datetime and a DST flag. Uses the configured Elixir time zone database
  (the same one `Mcp.Health`/`Mcp.Caldav` rely on for `DateTime.shift_zone`).
  """

  @doc "The server's configured local IANA zone (the default when none is given)."
  def local_tz, do: Application.get_env(:mcp, :local_tz, "Etc/UTC")

  @doc "The current instant described in `tz` (defaults to the server local zone)."
  def current_time(tz \\ nil) do
    tz = blank_to_nil(tz) || local_tz()

    case DateTime.now(tz) do
      {:ok, dt} -> {:ok, zone_info(dt, tz)}
      {:error, _} -> {:error, "Invalid IANA timezone: #{tz}"}
    end
  end

  @doc "Convert a HH:MM time (interpreted as today in source_tz) into target_tz."
  def convert(source_tz, time, target_tz) do
    with {:ok, {h, m}} <- parse_hhmm(time),
         {:ok, src_now} <- now_in(source_tz),
         {:ok, source_dt} <- at_wall_clock(DateTime.to_date(src_now), h, m, source_tz),
         {:ok, target_dt} <- shift(source_dt, target_tz) do
      {:ok,
       %{
         source: zone_info(source_dt, source_tz),
         target: zone_info(target_dt, target_tz),
         time_difference: diff(source_dt, target_dt)
       }}
    end
  end

  @doc "An IANA zone + offset-bearing ISO datetime + DST flag for a given instant."
  def zone_info(%DateTime{} = dt, tz) do
    dt = DateTime.truncate(dt, :second)
    %{timezone: tz, datetime: DateTime.to_iso8601(dt), is_dst: dt.std_offset != 0}
  end

  # ── internals ─────────────────────────────────────────────────────────────────

  defp now_in(tz) do
    case DateTime.now(tz) do
      {:ok, dt} -> {:ok, dt}
      {:error, _} -> {:error, "Invalid IANA timezone: #{tz}"}
    end
  end

  defp at_wall_clock(date, h, m, tz) do
    case DateTime.new(date, Time.new!(h, m, 0), tz) do
      {:ok, dt} -> {:ok, dt}
      # DST fall-back (ambiguous) / spring-forward (gap): pick a deterministic one.
      {:ambiguous, dt, _} -> {:ok, dt}
      {:gap, _, dt} -> {:ok, dt}
      {:error, _} -> {:error, "Invalid IANA timezone: #{tz}"}
    end
  end

  defp shift(dt, tz) do
    {:ok, DateTime.shift_zone!(dt, tz)}
  rescue
    _ -> {:error, "Invalid IANA timezone: #{tz}"}
  end

  defp diff(source_dt, target_dt) do
    src = source_dt.utc_offset + source_dt.std_offset
    tgt = target_dt.utc_offset + target_dt.std_offset
    hours = (tgt - src) / 3600
    sign = if hours >= 0, do: "+", else: ""
    "#{sign}#{trim_decimal(hours)}h"
  end

  # 6.0 -> "6", 5.5 -> "5.5", -5.0 -> "-5"  (matches the TS formatter)
  defp trim_decimal(n) do
    case n |> :erlang.float_to_binary(decimals: 2) |> String.replace(~r/\.?0+$/, "") do
      "" -> "0"
      "-0" -> "0"
      s -> s
    end
  end

  defp parse_hhmm(t) when is_binary(t) do
    case Regex.run(~r/^([01]?\d|2[0-3]):([0-5]\d)$/, t) do
      [_, h, m] -> {:ok, {String.to_integer(h), String.to_integer(m)}}
      _ -> {:error, ~s|Invalid time format: "#{t}". Expected HH:MM (24-hour).|}
    end
  end

  defp parse_hhmm(_), do: {:error, "time is required (24-hour HH:MM)."}

  defp blank_to_nil(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      t -> t
    end
  end

  defp blank_to_nil(_), do: nil
end
