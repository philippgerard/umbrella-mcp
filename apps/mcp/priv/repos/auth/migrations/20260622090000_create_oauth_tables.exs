defmodule Mcp.Repos.Auth.Migrations.CreateOauthTables do
  use Ecto.Migration

  def change do
    create table(:oauth_clients, primary_key: false) do
      add :client_id, :string, primary_key: true
      add :client_name, :string
      add :redirect_uris, :text, null: false
      add :grant_types, :text
      add :token_endpoint_auth_method, :string, default: "none"
      add :scope, :string
      add :client_id_issued_at, :integer
      timestamps(type: :utc_datetime)
    end

    create table(:oauth_auth_codes, primary_key: false) do
      add :code, :string, primary_key: true
      add :client_id, :string, null: false
      add :redirect_uri, :string, null: false
      add :code_challenge, :string, null: false
      add :code_challenge_method, :string, null: false
      add :scope, :string
      add :resource, :string
      add :sub, :string
      add :expires_at, :integer, null: false
      add :used, :boolean, null: false, default: false
      timestamps(type: :utc_datetime)
    end

    create table(:oauth_tokens) do
      add :access_token_hash, :string, null: false
      add :refresh_token_hash, :string
      add :client_id, :string
      add :scope, :string
      add :resource, :string
      add :sub, :string
      add :access_expires_at, :integer, null: false
      add :refresh_expires_at, :integer
      add :family_id, :string
      add :revoked, :boolean, null: false, default: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:oauth_tokens, [:access_token_hash])
    create unique_index(:oauth_tokens, [:refresh_token_hash])
    create index(:oauth_tokens, [:family_id])
  end
end
