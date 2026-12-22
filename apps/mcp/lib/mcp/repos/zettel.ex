defmodule Mcp.Repos.Zettel do
  @moduledoc "SQLite repo for the Zettelkasten context (zettel.db: agent-bridge notes + versioned documents)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
