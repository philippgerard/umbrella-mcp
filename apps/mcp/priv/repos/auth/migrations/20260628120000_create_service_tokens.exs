defmodule Mcp.Repos.Auth.Migrations.CreateServiceTokens do
  use Ecto.Migration

  # Named, scoped, revocable bearer tokens for non-interactive MCP clients
  # (agent runtimes, workflow automations, cron) — the static-token analogue of an OAuth
  # connection. Each token grants a fixed scope subset; only the sha256 hash is
  # stored (the plaintext is shown once at creation).
  def change do
    create table(:service_tokens) do
      add :name, :string, null: false
      add :token_hash, :string, null: false
      add :scope, :string, null: false
      add :last_used_at, :integer
      add :expires_at, :integer
      add :revoked, :boolean, null: false, default: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:service_tokens, [:token_hash])
  end
end
