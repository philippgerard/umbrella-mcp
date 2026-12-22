defmodule Mcp.Repos.Oban do
  @moduledoc "SQLite repo dedicated to Oban (oban.db, Engines.Lite)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
