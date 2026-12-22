defmodule Mcp.Repos.Approvals do
  @moduledoc """
  SQLite repo for the approval substrate (approvals.db, §13.5). Holds the
  human out-of-band confirmer's state: staged `pending_actions`, the hash-chained
  `approval_audit`, and the Console-mutation `console_audit`. Its own DB so it can
  be Litestream-replicated explicitly and survives the frequent auto-deploys
  (an in-flight approval must outlive a redeploy — poll-based park, §13.5.6).
  """
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
