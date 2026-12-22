defmodule Mcp.Repos.Parqet do
  @moduledoc "SQLite repo for the Parqet context (parqet.db: portfolios/holdings/activities/quotes/rent)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
