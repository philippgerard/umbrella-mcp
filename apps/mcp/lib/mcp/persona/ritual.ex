defmodule Mcp.Persona.Ritual do
  @moduledoc "A typed, time-bounded ritual overlay for one project agent."

  use Ecto.Schema
  import Ecto.Changeset

  schema "persona_rituals" do
    field(:agent_id, :string)
    field(:ritual_code, :string)
    field(:source, :string)
    field(:client_request_id, :string)
    field(:local_date, :string)
    field(:performed_at, :integer)
    field(:expires_at, :integer)
    field(:definition_json, :string)
    field(:modifiers_json, :string)
    field(:narrative, :string)
    field(:inserted_at, :integer)
  end

  @fields ~w(agent_id ritual_code source client_request_id local_date performed_at expires_at definition_json modifiers_json narrative inserted_at)a

  def changeset(ritual, attrs) do
    ritual
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_length(:agent_id, min: 1, max: 64)
    |> validate_length(:client_request_id, min: 1, max: 200)
    |> validate_number(:expires_at, greater_than: 0)
    |> validate_expiry()
    |> unique_constraint([:source, :client_request_id],
      name: :persona_rituals_source_client_request_id_index
    )
  end

  defp validate_expiry(changeset) do
    performed_at = get_field(changeset, :performed_at)
    expires_at = get_field(changeset, :expires_at)

    if is_integer(performed_at) and is_integer(expires_at) and expires_at <= performed_at do
      add_error(changeset, :expires_at, "must be after performed_at")
    else
      changeset
    end
  end
end
