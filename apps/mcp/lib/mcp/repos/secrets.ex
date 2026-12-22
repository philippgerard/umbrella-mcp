defmodule Mcp.Repos.Secrets do
  @moduledoc """
  Encrypted secrets store (`secrets.db`): owner-managed application credentials
  (email/caldav/kagi/alpaca/openrouter/...), AES-256-GCM at rest via `Mcp.Vault`.
  Separate from `oauth.db` so a credential rotation never touches the OAuth state.
  """
  use Ecto.Repo, otp_app: :mcp, adapter: Ecto.Adapters.SQLite3
end
