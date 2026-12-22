defmodule Mcp.Health.ProviderRefreshState do
  @moduledoc """
  Durable safety state for a provider refresh-token rotation.

  A refresh response can be lost after a provider has consumed a one-use token.
  Persisting the attempt before network I/O prevents a restart or later job from
  blindly replaying that same token.
  """
  use Ecto.Schema

  @primary_key {:provider, :string, autogenerate: false}
  schema "provider_refresh_state" do
    field :state, :string
    field :attempt_id, :string
    field :token_fingerprint, :string
    field :reason, :string
    field :started_at, :integer
    field :updated_at, :integer
  end
end
