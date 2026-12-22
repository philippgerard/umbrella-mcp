# On CI the run also lists its slowest tests. `--slowest` would do that too, but
# it turns on trace mode, which runs one test at a time and removes timeouts.
if System.get_env("CI") do
  ExUnit.start(formatters: [ExUnit.CLIFormatter, Mcp.SlowTestFormatter])
else
  ExUnit.start()
end

Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Auth, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Oban, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Logbook, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Zettel, :manual)

Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Health, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Music, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Mood, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Persona, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Insights, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Environment, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Todos, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Parqet, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Scalable, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Cron, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Approvals, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Llm, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Food, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Email, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Bank, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Crm, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Documents, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Triggers, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Audit, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.SyncDiagnostics, :manual)
Ecto.Adapters.SQL.Sandbox.mode(Mcp.Repos.Secrets, :manual)
