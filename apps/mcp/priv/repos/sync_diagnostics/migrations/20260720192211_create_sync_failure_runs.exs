defmodule Mcp.Repos.SyncDiagnostics.Migrations.CreateSyncFailureRuns do
  use Ecto.Migration

  def change do
    create table(:sync_failure_runs) do
      add :mcp, :string, null: false
      add :source_id, :string, null: false
      add :resource, :string, null: false
      add :outcome, :string, null: false
      add :summary, :text, null: false
      add :errors_json, :text, null: false
      add :error_count, :integer, null: false
      add :row_count, :integer
      add :duration_ms, :integer
      add :occurred_at, :integer, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:sync_failure_runs, [:mcp, :source_id, :occurred_at])
    create index(:sync_failure_runs, [:mcp, :source_id, :resource, :occurred_at])
  end
end
