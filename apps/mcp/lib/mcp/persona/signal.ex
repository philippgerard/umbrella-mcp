defmodule Mcp.Persona.Signal do
  @moduledoc """
  A typed, time-bounded and source-bound Persona context signal.

  Signal definitions and modifiers are trusted catalog snapshots. The schema
  intentionally has no free-form narrative or instruction field.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "persona_signals" do
    field(:agent_id, :string)
    field(:signal_code, :string)
    field(:source, :string)
    field(:client_request_id, :string)
    field(:occurred_at, :integer)
    field(:starts_at, :integer)
    field(:expires_at, :integer)
    field(:definition_json, :string)
    field(:modifiers_json, :string)
    field(:inserted_at, :integer)
  end

  @fields ~w(agent_id signal_code source client_request_id occurred_at starts_at expires_at definition_json modifiers_json inserted_at)a

  def changeset(signal, attrs) do
    signal
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_length(:agent_id, min: 1, max: 64)
    |> validate_length(:signal_code, min: 1, max: 100)
    |> validate_length(:source, min: 1, max: 200)
    |> validate_length(:client_request_id, min: 1, max: 200)
    |> validate_number(:expires_at, greater_than: 0)
    |> validate_expiry()
    |> unique_constraint([:source, :client_request_id],
      name: :persona_signals_source_client_request_id_index
    )
    |> foreign_key_constraint(:agent_id)
  end

  defp validate_expiry(changeset) do
    starts_at = get_field(changeset, :starts_at)
    expires_at = get_field(changeset, :expires_at)

    if is_integer(starts_at) and is_integer(expires_at) and expires_at <= starts_at do
      add_error(changeset, :expires_at, "must be after starts_at")
    else
      changeset
    end
  end
end
