defmodule Mcp.Repos.Bank do
  @moduledoc """
  SQLite repo for the Bank context (bank.db) — PSD2/Enable Banking (§10.2), the
  HIGHEST-sensitivity data in the umbrella. Holds the synced AISP cache
  (sessions/accounts/transactions/balances) + local curation
  (categories/rules/merchant aliases) + job bookkeeping. Foreign keys ON.
  At-rest encryption is deferred (volume-level for now, §0.5 (2)).
  """
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
