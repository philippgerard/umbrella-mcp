defmodule Mcp.Repos.SyncDiagnostics do
  @moduledoc """
  Bounded operational diagnostics for periodic data-source syncs.

  This store contains only redacted failed or partial runs. Keeping it separate
  prevents diagnostic writes and retention pruning from contending with domain
  data or the higher-volume MCP request log.
  """
  use Ecto.Repo, otp_app: :mcp, adapter: Ecto.Adapters.SQLite3
end
