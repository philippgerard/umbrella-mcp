defmodule Mcp.Scalable.OAuthRegistration do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "scalable_oauth_registrations" do
    field(:id, :integer, primary_key: true, default: 1)
    field(:client_id, :string)
    field(:redirect_uri, :string)
    field(:client_id_issued_at, :integer)
    field(:registered_at, :integer)
    field(:updated_at, :integer)
  end

  def changeset(registration, attrs) do
    registration
    |> cast(attrs, [
      :id,
      :client_id,
      :redirect_uri,
      :client_id_issued_at,
      :registered_at,
      :updated_at
    ])
    |> validate_required([:id, :client_id, :redirect_uri, :registered_at, :updated_at])
    |> validate_number(:id, equal_to: 1)
  end
end
