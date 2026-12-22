defmodule Mcp.Environment.SyncState do
  @moduledoc "Named background-sync bookkeeping using Unix-millisecond timestamps."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:name, :string, autogenerate: false}
  @fields ~w(name last_run_at last_success_at last_error last_row_count cursor)a

  schema "environment_sync_state" do
    field :cursor, :string
    field :last_run_at, :integer
    field :last_success_at, :integer
    field :last_error, :string
    field :last_row_count, :integer
  end

  def changeset(sync_state, attrs) do
    sync_state
    |> cast(attrs, @fields)
    |> validate_required([:name, :last_run_at])
    |> validate_number(:last_run_at, greater_than_or_equal_to: 0)
    |> validate_number(:last_success_at, greater_than_or_equal_to: 0)
    |> validate_number(:last_row_count, greater_than_or_equal_to: 0)
  end
end
