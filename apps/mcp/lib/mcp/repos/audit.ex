defmodule Mcp.Repos.Audit do
  @moduledoc """
  Observability store (`audit.db`): the MCP request log — one row per `tools/call`
  with its arguments, result, calling connection, and timing. Owner-only (surfaced
  in the Console). Separate from the security/approvals repo so the high-volume
  request stream never contends with the audit trail.
  """
  use Ecto.Repo, otp_app: :mcp, adapter: Ecto.Adapters.SQLite3
end
