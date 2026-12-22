defmodule Mcp.Repos.Scalable do
  @moduledoc "SQLite repo for Scalable OAuth registration, tokens, and connection health."

  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
