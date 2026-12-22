defmodule Mcp.Repos.Llm do
  @moduledoc """
  SQLite repo for the LLM gateway ledger (llm.db, §11). Metadata-only cost/usage
  ledger — never prompt/response bodies. Its own DB so the Console cost view (D3)
  reads it in-process and it can be Litestream-replicated explicitly.
  """
  use Ecto.Repo,
    otp_app: :mcp,
    adapter: Ecto.Adapters.SQLite3
end
