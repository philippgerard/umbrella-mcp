defmodule Mcp.Environment.Place do
  @moduledoc "A canonical provider-backed place used by location and environmental records."
  use Ecto.Schema
  import Ecto.Changeset

  @fields ~w(canonical_label country_code latitude longitude timezone provider provider_id home created_at updated_at)a

  schema "places" do
    field :canonical_label, :string
    field :country_code, :string
    field :latitude, :float
    field :longitude, :float
    field :timezone, :string
    field :provider, :string
    field :provider_id, :string
    field :home, :boolean, default: false
    field :created_at, :integer
    field :updated_at, :integer
  end

  def changeset(place, attrs) do
    place
    |> cast(attrs, @fields)
    |> update_change(:canonical_label, &String.trim/1)
    |> update_change(:country_code, fn
      nil -> nil
      value -> String.upcase(value)
    end)
    |> update_change(:timezone, &String.trim/1)
    |> update_change(:provider, &String.trim/1)
    |> update_change(:provider_id, &String.trim/1)
    |> validate_required([
      :canonical_label,
      :latitude,
      :longitude,
      :timezone,
      :provider,
      :provider_id,
      :home,
      :created_at,
      :updated_at
    ])
    |> validate_length(:canonical_label, min: 1, max: 240)
    |> validate_length(:country_code, is: 2)
    |> validate_number(:latitude, greater_than_or_equal_to: -90, less_than_or_equal_to: 90)
    |> validate_number(:longitude,
      greater_than_or_equal_to: -180,
      less_than_or_equal_to: 180
    )
    |> validate_number(:created_at, greater_than_or_equal_to: 0)
    |> validate_number(:updated_at, greater_than_or_equal_to: 0)
    |> unique_constraint(:provider, name: "places_provider_provider_id_index")
  end
end
