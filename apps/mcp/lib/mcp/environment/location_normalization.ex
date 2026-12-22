defmodule Mcp.Environment.LocationNormalization do
  @moduledoc "Cached city-level normalization for a hashed calendar location input."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:source_hash, :string, autogenerate: false}
  @fields ~w(source_hash city country_code confidence model created_at updated_at)a

  schema "location_normalizations" do
    field :city, :string
    field :country_code, :string
    field :confidence, :string
    field :model, :string
    field :created_at, :integer
    field :updated_at, :integer
  end

  def changeset(normalization, attrs) do
    normalization
    |> cast(attrs, @fields)
    |> update_change(:source_hash, &String.downcase/1)
    |> update_change(:city, &String.trim/1)
    |> update_change(:country_code, &(&1 |> String.trim() |> String.upcase()))
    |> validate_required([
      :source_hash,
      :city,
      :country_code,
      :confidence,
      :created_at,
      :updated_at
    ])
    |> validate_format(:source_hash, ~r/^[0-9a-f]{64}$/)
    |> validate_length(:city, min: 1, max: 100)
    |> validate_length(:country_code, is: 2)
    |> validate_inclusion(:confidence, ["high"])
    |> validate_length(:model, max: 200)
    |> validate_number(:created_at, greater_than_or_equal_to: 0)
    |> validate_number(:updated_at, greater_than_or_equal_to: 0)
  end
end
