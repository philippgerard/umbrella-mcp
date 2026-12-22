defmodule Mcp.Persona.Profile do
  @moduledoc "A stable project-agent profile that bounds daily persona variation."

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:agent_id, :string, autogenerate: false}
  schema "agent_profiles" do
    field(:display_name, :string)
    field(:role_code, :string)
    field(:profile_version, :string)
    field(:baseline_json, :string)
    field(:expression_json, :string)
    field(:inserted_at, :integer)
    field(:updated_at, :integer)
  end

  @fields ~w(agent_id display_name role_code profile_version baseline_json expression_json inserted_at updated_at)a

  def changeset(profile, attrs) do
    profile
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_length(:agent_id, min: 1, max: 64)
    |> validate_change(:agent_id, fn :agent_id, agent_id ->
      case Mcp.AgentId.validate(agent_id) do
        {:ok, _agent_id} -> []
        {:error, reason} -> [agent_id: reason]
      end
    end)
    |> validate_length(:display_name, min: 1, max: 100)
    |> unique_constraint(:agent_id)
  end
end
