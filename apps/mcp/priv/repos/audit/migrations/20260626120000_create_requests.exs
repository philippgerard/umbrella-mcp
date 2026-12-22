defmodule Mcp.Repos.Audit.Migrations.CreateRequests do
  use Ecto.Migration

  def change do
    create table(:mcp_requests) do
      add :at, :integer, null: false
      add :client_id, :string
      add :tool, :string, null: false
      add :scope, :string
      add :status, :string, null: false
      add :duration_ms, :integer
      add :params_json, :text
      add :result_json, :text
    end

    create index(:mcp_requests, [:at])
    create index(:mcp_requests, [:client_id])
    create index(:mcp_requests, [:tool])
  end
end
