defmodule Mcp.Health.Whoop.Redate do
  @moduledoc """
  One-off wake-day re-dating of whoop `biometric_daily` rows from their stored
  `raw_payload` (`{"cycle","recovery","sleep"}` — the same shape in TS-era and
  Elixir-era rows). Invoked by the 20260707120000 data migration; rows synced
  after that carry the convention from `Mcp.Health.Whoop.Sync` directly.

  Recomputes through `Mcp.Health.Whoop.WakeDate` so backfill and live sync can
  never diverge. Idempotent (pure recompute; a second run updates nothing),
  deliberately does NOT touch `updated_at` (a mass bump would let whoop rows
  shadow same-date withings rows in `daily_summary`'s latest-updated pick),
  and counts undecodable/undatable payloads as `skipped` instead of failing
  the deploy. Manual rows (`whoop-daily-<date>` keys) are outside the
  `whoop-cycle-%` filter and untouched.
  """
  alias Mcp.Health
  alias Mcp.Health.Whoop.WakeDate

  @doc "Re-date all whoop-cycle rows. Returns %{updated: n, unchanged: n, skipped: n}."
  def run(repo \\ Mcp.Repos.Health, tz \\ nil) do
    tz = tz || Health.tz()

    %{rows: rows} =
      repo.query!(
        """
        SELECT id, local_date, raw_payload FROM biometric_daily
        WHERE source = 'whoop' AND source_event_id LIKE 'whoop-cycle-%'
        """,
        []
      )

    Enum.reduce(rows, %{updated: 0, unchanged: 0, skipped: 0}, fn [id, old, raw], acc ->
      case wake_date(raw, tz) do
        nil ->
          %{acc | skipped: acc.skipped + 1}

        ^old ->
          %{acc | unchanged: acc.unchanged + 1}

        new ->
          repo.query!("UPDATE biometric_daily SET local_date = ? WHERE id = ?", [new, id])
          %{acc | updated: acc.updated + 1}
      end
    end)
  end

  defp wake_date(raw, tz) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{"cycle" => cycle} = payload} when is_map(cycle) ->
        WakeDate.from_payload(cycle, payload["sleep"], tz)

      _ ->
        nil
    end
  end

  defp wake_date(_, _), do: nil
end
