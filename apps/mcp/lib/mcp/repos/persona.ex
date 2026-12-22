defmodule Mcp.Repos.Persona do
  @moduledoc "SQLite repo for project-agent profiles, daily persona states, and rituals (persona.db)."

  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
