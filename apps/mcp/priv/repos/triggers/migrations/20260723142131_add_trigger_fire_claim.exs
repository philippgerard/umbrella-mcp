defmodule Mcp.Repos.Triggers.Migrations.AddTriggerFireClaim do
  use Ecto.Migration

  def up do
    alter table(:triggers) do
      add :fire_claim_token, :text
      add :fire_claim_until, :text
    end
  end

  def down do
    alter table(:triggers) do
      remove :fire_claim_token
      remove :fire_claim_until
    end
  end
end
