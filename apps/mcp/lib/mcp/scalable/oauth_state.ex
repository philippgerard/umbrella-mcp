defmodule Mcp.Scalable.OAuthState do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:state, :string, autogenerate: false}
  schema "scalable_oauth_states" do
    field(:code_verifier, Mcp.Encrypted.Binary, redact: true)
    field(:created_at, :integer)
    field(:expires_at, :integer)
  end

  def changeset(state, attrs) do
    state
    |> cast(attrs, [:state, :code_verifier, :created_at, :expires_at])
    |> validate_required([:state, :code_verifier, :created_at, :expires_at])
  end
end
