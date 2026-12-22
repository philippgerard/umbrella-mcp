defmodule Mcp.Repos.Cron do
  @moduledoc "SQLite repo for the Cron context (cron.db: the jobs/runs scheduler registry)."
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
