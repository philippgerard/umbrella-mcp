defmodule Mcp.Repos.Crm do
  @moduledoc "SQLite repo for the CRM context (crm.db: relationship data keyed by CardDAV contact UID)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
