defmodule Mcp.Llm.Provider do
  @moduledoc """
  Behaviour every LLM provider adapter implements (§11 — provider-agnostic). A
  provider is API-key only (no subscription OAuth). `chat/3` takes the resolved
  model, OpenAI-shaped messages, and opts; returns the completion text + usage.
  """

  @type message :: %{required(:role) => String.t(), required(:content) => term()}
  @type result :: %{
          text: String.t(),
          usage: %{
            prompt_tokens: integer() | nil,
            completion_tokens: integer() | nil,
            total_tokens: integer() | nil,
            cost_usd: float() | nil
          },
          model: String.t()
        }

  @callback chat(model :: String.t(), messages :: [message()], opts :: keyword()) ::
              {:ok, result()} | {:error, term()}
end
