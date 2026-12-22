defmodule Mcp.Repos.Health.Migrations.RedateWhoopBiometricWakeDay do
  use Ecto.Migration

  # Data-only backfill: whoop biometric rows used to be dated by cycle start
  # (sleep onset), which filed every pre-midnight night under the previous day
  # and produced duplicate/missing dates around post-midnight bedtimes.
  # Re-date every whoop-cycle row to its wake day from the stored raw_payload
  # (Mcp.Health.Whoop.Redate / WakeDate — the same rule the sync now writes).
  # No schema change, so the adopt-in-place/additive rule holds; runs at boot
  # before Oban's first sync. The printed counts are the deploy-log
  # verification signal.
  def up do
    counts = Mcp.Health.Whoop.Redate.run(repo())
    IO.puts("whoop wake-day redate: #{inspect(counts)}")
  end

  def down, do: :ok
end
