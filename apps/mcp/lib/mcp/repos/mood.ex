defmodule Mcp.Repos.Mood do
  @moduledoc "SQLite repo for structured reported and observed mood entries (mood.db)."

  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
