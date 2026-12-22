defmodule Mcp.Persona.DailyComposition do
  @moduledoc """
  The persisted V2 facet composition for one immutable daily Persona state.

  Keeping the composition in a companion table lets existing V1 daily-state
  rows remain valid without a data rewrite.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:daily_state_id, :id, autogenerate: false}
  schema "persona_daily_compositions" do
    field(:agent_id, :string)
    field(:local_date, :string)
    field(:schema_version, :integer, default: 2)
    field(:catalog_version, :string)
    field(:scheduler_version, :string)
    field(:facets_json, :string)
    field(:episode_json, :string, default: "{}")
    field(:combination_fingerprint, :string)
    field(:selection_trace_json, :string)
    field(:inserted_at, :integer)
  end

  @fields ~w(daily_state_id agent_id local_date schema_version catalog_version scheduler_version facets_json episode_json combination_fingerprint selection_trace_json inserted_at)a

  def changeset(composition, attrs) do
    composition
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_length(:agent_id, min: 1, max: 64)
    |> validate_length(:local_date, is: 10)
    |> validate_number(:schema_version, greater_than_or_equal_to: 2)
    |> validate_length(:catalog_version, min: 1, max: 100)
    |> validate_length(:scheduler_version, min: 1, max: 100)
    |> validate_length(:combination_fingerprint, min: 1, max: 128)
    |> unique_constraint([:agent_id, :local_date],
      name: :persona_daily_compositions_agent_id_local_date_index
    )
    |> foreign_key_constraint(:daily_state_id)
    |> foreign_key_constraint(:agent_id)
  end
end
