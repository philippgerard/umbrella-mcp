defmodule Mcp.Repos.Auth.Migrations.AddRefreshRotationGraceToOauthTokens do
  use Ecto.Migration

  def up do
    alter table(:oauth_tokens) do
      add :rotated_at, :integer
    end

    # Existing revoked rows predate rotation classification. Treat any reuse as
    # outside the grace window so a legacy replay retains fail-closed semantics.
    execute("UPDATE oauth_tokens SET rotated_at = 0 WHERE revoked = 1")
  end

  def down do
    alter table(:oauth_tokens) do
      remove :rotated_at
    end
  end
end
