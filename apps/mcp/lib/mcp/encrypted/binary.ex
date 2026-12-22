defmodule Mcp.Encrypted.Binary do
  @moduledoc "Ecto type that encrypts a binary field at rest via `Mcp.Vault`."
  use Cloak.Ecto.Binary, vault: Mcp.Vault
end
