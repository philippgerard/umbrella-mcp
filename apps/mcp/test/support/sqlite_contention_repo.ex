defmodule Mcp.SQLiteContentionRepo do
  @moduledoc false

  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
