defmodule Mcp.Repos.Cron.Migrations.AddActionBinding do
  use Ecto.Migration

  def up do
    alter table(:jobs) do
      add :action_kind, :text, null: false, default: ""
      add :action_fingerprint, :text, null: false, default: ""
    end

    # Pre-gate jobs have no approved action-spec binding. Stop them before the
    # scheduler can fire; the owner must update/approve each rule to resume it.
    execute("UPDATE jobs SET enabled = 0, next_run_at = NULL")
  end

  def down do
    alter table(:jobs) do
      remove :action_kind
      remove :action_fingerprint
    end
  end
end
