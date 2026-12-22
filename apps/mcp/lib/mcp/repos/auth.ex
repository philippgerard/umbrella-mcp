defmodule Mcp.Repos.Auth do
  @moduledoc "SQLite repo for the Auth/Gateway context (oauth.db)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
