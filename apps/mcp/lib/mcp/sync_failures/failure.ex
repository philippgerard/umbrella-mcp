defmodule Mcp.SyncFailures.Failure do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "sync_failure_runs" do
    field :mcp, :string
    field :source_id, :string
    field :resource, :string
    field :outcome, :string
    field :summary, :string
    field :errors_json, :string
    field :error_count, :integer
    field :row_count, :integer
    field :duration_ms, :integer
    field :oban_job_id, :integer
    field :occurred_at, :integer
    field :errors, {:array, :map}, virtual: true, default: []

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @fields ~w(mcp source_id resource outcome summary errors_json error_count row_count duration_ms oban_job_id occurred_at)a

  def changeset(failure, attrs) do
    failure
    |> cast(attrs, @fields)
    |> validate_required(
      ~w(mcp source_id resource outcome summary errors_json error_count occurred_at)a
    )
    |> validate_inclusion(:outcome, ["failed", "partial"])
    |> validate_length(:mcp, max: 100)
    |> validate_length(:source_id, max: 100)
    |> validate_length(:resource, max: 200)
    |> validate_length(:summary, max: 1_000)
    |> validate_number(:error_count, greater_than: 0)
    |> validate_number(:row_count, greater_than_or_equal_to: 0)
    |> validate_number(:duration_ms, greater_than_or_equal_to: 0)
    |> validate_number(:oban_job_id, greater_than: 0)
    |> validate_number(:occurred_at, greater_than: 0)
  end
end
