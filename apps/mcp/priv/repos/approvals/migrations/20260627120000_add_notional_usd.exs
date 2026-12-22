defmodule Mcp.Repos.Approvals.Migrations.AddNotionalUsd do
  use Ecto.Migration

  # L5: persist each auto-execution's resolved notional (USD) at reservation time,
  # so the delegated daily-notional cap sums stored values — stable across price
  # moves and restarts — instead of recomputing each prior order from LIVE prices
  # (which drifted with the market and counted now-unpriceable orders as $0).
  def up do
    alter table(:pending_actions) do
      add :notional_usd, :float
    end
  end

  def down do
    alter table(:pending_actions) do
      remove :notional_usd, :float
    end
  end
end
