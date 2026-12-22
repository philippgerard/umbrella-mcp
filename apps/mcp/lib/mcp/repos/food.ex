defmodule Mcp.Repos.Food do
  @moduledoc "SQLite repo for the Food context (foodlog.db: entries/items/goals/weight/profile…)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
