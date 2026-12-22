defmodule Mcp.Repos.SyncDiagnostics.Migrations.AddObanJobIdToFailureRuns do
  use Ecto.Migration

  def change do
    alter table(:sync_failure_runs) do
      add :oban_job_id, :integer
    end

    create unique_index(:sync_failure_runs, [:mcp, :source_id, :resource, :oban_job_id],
             where: "oban_job_id IS NOT NULL"
           )
  end
end
