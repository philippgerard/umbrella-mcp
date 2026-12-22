defmodule Mcp.Music.SyncState do
  @moduledoc "Durable checkpoint and outcome ledger for one Music synchronization lane."

  use Ecto.Schema

  @primary_key {:kind, :string, autogenerate: false}
  schema "sync_state" do
    field :username, :string
    field :status, :string
    field :from_s, :integer
    field :to_s, :integer
    field :cursor_s, :integer
    field :target_s, :integer
    field :cutoff_s, :integer
    field :next_page, :integer
    field :total_pages, :integer
    field :total, :integer
    field :rows_imported, :integer, default: 0
    field :pages_processed, :integer
    field :consecutive_errors, :integer, default: 0
    field :last_row_count, :integer
    field :last_run_at, :integer
    field :last_success_at, :integer
    field :last_error, :string
    field :started_at, :integer
    field :completed_at, :integer
    field :metadata, :string
    field :updated_at, :integer
  end
end
