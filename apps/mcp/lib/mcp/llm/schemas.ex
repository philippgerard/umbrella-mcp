defmodule Mcp.Llm.Call do
  @moduledoc "A single LLM completion ledger row (§11 — metadata only)."
  use Ecto.Schema

  schema "llm_calls" do
    field :at, :integer
    field :provider, :string
    field :model, :string
    field :context, :string
    field :task, :string
    field :connection_id, :string
    field :prompt_tokens, :integer
    field :completion_tokens, :integer
    field :total_tokens, :integer
    field :cost_usd, :float
    field :latency_ms, :integer
    field :status, :string
    field :error, :string
    field :prompt_sha, :string
  end
end

defmodule Mcp.Llm.Override do
  @moduledoc "A runtime per-context (per-MCP) model override (§13.7 D4)."
  use Ecto.Schema

  schema "llm_overrides" do
    field :context, :string
    field :task, :string
    field :model, :string
    field :updated_at, :integer
    field :updated_by, :string
  end
end
