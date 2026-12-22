defmodule Mcp.Scalable.OAuthToken do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "scalable_oauth_tokens" do
    field(:id, :integer, primary_key: true, default: 1)
    field(:access_token, Mcp.Encrypted.Binary, redact: true)
    field(:refresh_token, Mcp.Encrypted.Binary, redact: true)
    field(:token_type, :string, default: "Bearer")
    field(:scope, :string)
    field(:expires_at, :integer)
    field(:obtained_at, :integer)
    field(:updated_at, :integer)
    field(:last_error, :string)
    field(:last_error_at, :integer)
  end

  def changeset(token, attrs) do
    token
    |> cast(attrs, [
      :id,
      :access_token,
      :refresh_token,
      :token_type,
      :scope,
      :expires_at,
      :obtained_at,
      :updated_at,
      :last_error,
      :last_error_at
    ])
    |> validate_required([:id, :access_token, :token_type, :obtained_at, :updated_at])
    |> validate_number(:id, equal_to: 1)
  end
end
