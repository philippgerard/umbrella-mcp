defmodule Mcp.Environment.LocationAdapters.Adapter do
  @moduledoc """
  Behaviour for provider-specific location payload adapters.

  Adapters detect and normalize payloads only. The Environment context owns
  persistence, validation, and timeline precedence.
  """

  @callback format() :: atom()
  @callback matches?(term()) :: boolean()
  @callback normalize(term(), keyword()) :: {:ok, map()} | {:error, atom()}
end
