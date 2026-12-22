defmodule Mcp.Repos.Logbook do
  @moduledoc "SQLite repo for the Logbook context (logbook.db, FTS5)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
