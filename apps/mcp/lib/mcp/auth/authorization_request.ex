defmodule Mcp.Auth.AuthorizationRequest do
  @moduledoc """
  A short-lived, single-use OAuth authorization transaction staged on the public
  origin and approved on the private Console origin.

  The row is the authority boundary: client metadata, redirect URI, PKCE,
  requested/selected scopes, factor requirement, and WebAuthn challenge stay
  server-side and are consumed atomically when the authorization code is issued.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "oauth_authorization_requests" do
    field(:client_id, :string)
    field(:client_name, :string)
    field(:redirect_uri, :string)
    field(:code_challenge, :string)
    field(:code_challenge_method, :string)
    field(:requested_scope, :string)
    field(:selected_scope, :string)
    field(:resource, :string)
    field(:state, :string)
    field(:status, :string, default: "pending")
    field(:passkey_required, :boolean, default: false)
    field(:challenge, :binary)
    field(:challenge_expires_at, :integer)
    field(:authentication_method, :string)
    field(:credential_id, :string)
    field(:expires_at, :integer)
    field(:consumed_at, :integer)
    timestamps(type: :utc_datetime)
  end
end
