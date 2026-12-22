defmodule Mcp.Repos.Secrets.Migrations.CreateSecrets do
  use Ecto.Migration

  def change do
    create table(:secrets) do
      add :context, :string, null: false
      add :key, :string, null: false
      # AES-256-GCM ciphertext (Cloak); never stored or logged in plaintext.
      add :value, :binary, null: false
      add :updated_at, :integer, null: false
      add :updated_by, :string
    end

    create unique_index(:secrets, [:context, :key])
  end
end
