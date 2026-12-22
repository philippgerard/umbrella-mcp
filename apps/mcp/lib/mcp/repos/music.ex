defmodule Mcp.Repos.Music do
  @moduledoc "SQLite repo for the Music context (music.db)."

  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
