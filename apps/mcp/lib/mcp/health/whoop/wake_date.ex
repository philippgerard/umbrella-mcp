defmodule Mcp.Health.Whoop.WakeDate do
  @moduledoc """
  Wake-day dating for Whoop cycles: a cycle's `biometric_daily` row belongs to
  the local calendar day the owner woke up into. That matches the Whoop app's
  attribution (recovery is computed at wake) and the wake-day `date` the
  Withings sleep rows in the same table already use — dating by
  `cycle["start"]` (sleep onset) filed every pre-midnight night under the
  previous day and produced duplicate/missing dates around post-midnight
  bedtimes.

  Preference order: the joined sleep's `end` (the wake instant, present even
  for the current cycle whose `cycle["end"]` is null), then `cycle["end"]`
  (the NEXT sleep onset), then `cycle["start"]` (this cycle's own onset).
  Onsets map to a wake day via a noon rule: an onset at/after 12:00 local is
  an evening bedtime, one before 12:00 is a post-midnight bedtime, and the
  adjacent wake shifts a day accordingly.

  Shared by the live sync and the `Redate` backfill so the two conventions
  can never diverge.
  """

  @doc """
  Wake-day local date (`YYYY-MM-DD`) for a cycle + its joined sleep (may be
  nil). Returns nil when no instant is present/parseable.
  """
  def from_payload(cycle, sleep, tz) do
    sleep_end = is_map(sleep) && sleep["end"]

    cond do
      is_binary(sleep_end) -> to_local_date(sleep_end, tz)
      is_binary(cycle["end"]) -> onset_wake_date(cycle["end"], tz, :wake_before_onset)
      is_binary(cycle["start"]) -> onset_wake_date(cycle["start"], tz, :wake_after_onset)
      true -> nil
    end
  end

  # The wake adjacent to a sleep-onset instant. cycle["end"] is the onset
  # AFTER the wake (evening onset -> wake earlier the same day; post-midnight
  # onset -> the wake was the previous day). cycle["start"] is the onset
  # BEFORE the wake (evening onset -> wake the next morning; post-midnight
  # onset -> wake later that same day).
  defp onset_wake_date(iso, tz, rel) do
    case shift_local(iso, tz) do
      nil ->
        nil

      dt ->
        shift =
          case {rel, dt.hour >= 12} do
            {:wake_before_onset, true} -> 0
            {:wake_before_onset, false} -> -1
            {:wake_after_onset, true} -> 1
            {:wake_after_onset, false} -> 0
          end

        dt |> DateTime.to_date() |> Date.add(shift) |> Date.to_iso8601()
    end
  end

  defp to_local_date(iso, tz) do
    case shift_local(iso, tz) do
      nil -> nil
      dt -> dt |> DateTime.to_date() |> Date.to_iso8601()
    end
  end

  defp shift_local(iso, tz) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.shift_zone!(dt, tz)
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
