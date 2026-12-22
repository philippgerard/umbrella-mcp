defmodule Mcp.Repos.Todos do
  @moduledoc "SQLite repo for the Todos context (todos.db: local durable tasks plus CalDAV VTODO sync identity)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
