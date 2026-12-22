defmodule Mcp.Persona.DailyState do
  @moduledoc "One immutable generated persona snapshot per project agent and local date."

  use Ecto.Schema
  import Ecto.Changeset

  schema "agent_daily_states" do
    field(:agent_id, :string)
    field(:local_date, :string)
    field(:timezone, :string)
    field(:seed, :string)
    field(:generator_version, :string)
    field(:archetype_code, :string)
    field(:headline, :string)
    field(:self_report, :string)
    field(:archetype_json, :string)
    field(:axes_json, :string)
    field(:phases_json, :string)
    field(:carryover_json, :string)
    field(:generated_at, :integer)
    field(:inserted_at, :integer)
    field(:updated_at, :integer)
  end

  @fields ~w(agent_id local_date timezone seed generator_version archetype_code headline self_report archetype_json axes_json phases_json carryover_json generated_at inserted_at updated_at)a

  def changeset(state, attrs) do
    state
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_length(:agent_id, min: 1, max: 64)
    |> validate_length(:local_date, is: 10)
    |> validate_length(:headline, min: 1, max: 160)
    |> validate_length(:self_report, min: 1, max: 500)
    |> unique_constraint([:agent_id, :local_date],
      name: :agent_daily_states_agent_id_local_date_index
    )
  end
end
