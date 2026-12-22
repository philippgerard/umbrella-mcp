defmodule Mcp.Repos.Environment do
  @moduledoc "SQLite repo for inferred location and environmental records."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
