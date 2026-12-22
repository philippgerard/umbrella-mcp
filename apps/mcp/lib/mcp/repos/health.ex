defmodule Mcp.Repos.Health do
  @moduledoc "SQLite repo for the Health context (health.db: wide concept tables)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
