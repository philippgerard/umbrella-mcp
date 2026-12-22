defmodule Mcp.Repos.Insights do
  @moduledoc "SQLite repo for persisted cross-context insight pattern candidates (insights.db)."

  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
