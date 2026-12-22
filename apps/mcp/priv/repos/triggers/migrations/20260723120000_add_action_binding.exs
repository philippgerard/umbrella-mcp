defmodule Mcp.Repos.Triggers.Migrations.AddActionBinding do
  use Ecto.Migration

  def up do
    alter table(:triggers) do
      add :action_kind, :text, null: false, default: ""
      add :action_fingerprint, :text, null: false, default: ""
    end

    # Pre-gate rules have no approved action-spec binding. Stop them before an
    # event/poll can fire; the owner must update/approve each rule to resume it.
    execute("UPDATE triggers SET enabled = 0")
  end

  def down do
    alter table(:triggers) do
      remove :action_kind
      remove :action_fingerprint
    end
  end
end
