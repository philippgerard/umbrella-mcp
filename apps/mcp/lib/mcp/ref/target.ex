defmodule Mcp.Ref.Target do
  @moduledoc """
  Behaviour for strict `life://` reference targets.

  Target modules define their canonical URI segment, readable scope, supported
  cross-context capabilities, and content-free resolution/summary functions.
  """

  @callback host() :: String.t()
  @callback kind() :: String.t()
  @callback target_type() :: atom()
  @callback required_scope() :: String.t()
  @callback capabilities() :: [atom()]
  @callback valid_id?(String.t()) :: boolean()
  @callback resolve(Mcp.Ref.t()) :: {:ok, map()} | {:error, atom()}
  @callback summary(Mcp.Ref.t()) :: {:ok, map()} | {:error, atom()}
end
