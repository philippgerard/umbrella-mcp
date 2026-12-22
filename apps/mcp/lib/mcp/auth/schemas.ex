defmodule Mcp.Auth.Client do
  @moduledoc "A dynamically-registered OAuth client (RFC 7591 DCR)."
  use Ecto.Schema

  @primary_key {:client_id, :string, autogenerate: false}
  schema "oauth_clients" do
    field :client_name, :string
    field :redirect_uris, :string
    field :grant_types, :string
    field :token_endpoint_auth_method, :string, default: "none"
    field :scope, :string
    field :client_id_issued_at, :integer
    timestamps(type: :utc_datetime)
  end
end

defmodule Mcp.Auth.AuthCode do
  @moduledoc "A single-use authorization code bound to a PKCE challenge."
  use Ecto.Schema

  @primary_key {:code, :string, autogenerate: false}
  schema "oauth_auth_codes" do
    field :client_id, :string
    field :redirect_uri, :string
    field :code_challenge, :string
    field :code_challenge_method, :string
    field :scope, :string
    field :resource, :string
    field :sub, :string
    field :expires_at, :integer
    field :used, :boolean, default: false
    timestamps(type: :utc_datetime)
  end
end

defmodule Mcp.Auth.Token do
  @moduledoc """
  An issued access+refresh pair. Tokens are opaque random strings; only their
  SHA-256 hashes are stored. `family_id` groups a rotation lineage so a replayed
  (already-rotated) refresh token can revoke the whole family.
  """
  use Ecto.Schema

  schema "oauth_tokens" do
    field :access_token_hash, :string
    field :refresh_token_hash, :string
    field :client_id, :string
    field :scope, :string
    field :resource, :string
    field :sub, :string
    field :access_expires_at, :integer
    field :refresh_expires_at, :integer
    field :family_id, :string
    field :revoked, :boolean, default: false
    field :rotated_at, :integer
    timestamps(type: :utc_datetime)
  end
end

defmodule Mcp.Auth.WebauthnCredential do
  @moduledoc """
  An enrolled WebAuthn authenticator (passkey) belonging to the owner (§13.2).
  `credential_id` is base64url of the raw credential id (the unique handle);
  `public_key` is the COSE key map term_to_binary-encoded; `sign_count` is bumped
  on each successful assertion (clone-detection). Epoch-second timestamps.
  """
  use Ecto.Schema

  schema "webauthn_credentials" do
    field :credential_id, :string
    field :public_key, :binary
    field :aaguid, :string
    field :sign_count, :integer, default: 0
    field :label, :string
    field :transports, :string
    field :created_at, :integer
    field :last_used_at, :integer
  end
end

defmodule Mcp.Auth.ServiceToken do
  @moduledoc """
  A named, scoped, revocable bearer token for a non-interactive MCP client
  (an agent runtime, a workflow automation, cron…). The static-token analogue of
  an OAuth connection: it grants a fixed `scope` subset to `/mcp`. Only the
  sha256 `token_hash` is stored; `expires_at` (unix-seconds, nullable = never),
  `last_used_at` is bumped on use.
  """
  use Ecto.Schema

  schema "service_tokens" do
    field :name, :string
    field :token_hash, :string
    field :scope, :string
    field :last_used_at, :integer
    field :expires_at, :integer
    field :revoked, :boolean, default: false
    timestamps(type: :utc_datetime)
  end
end
