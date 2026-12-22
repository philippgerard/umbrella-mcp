defmodule Mcp.Finance.Source.Scalable do
  @moduledoc """
  Scalable Capital as a Finance peer source.

  The hosted MCP publishes operation names but not stable response schemas. The
  source is registered now so `finance:read` deliberately inherits
  `scalable:read`, while aggregate normalization stays fail-closed until an
  authenticated runtime schema/payload capture has been reviewed. Direct,
  allowlisted reads remain available through `scalable.list_capabilities` and
  `scalable.read`.
  """

  @behaviour Mcp.Finance.AccountSource

  @pending_contract_reason "Scalable is connected, but finance aggregation awaits review of its account-specific runtime response schemas; use scalable.list_capabilities and scalable.read for direct reads"

  @impl true
  def source_id, do: "scalable"

  @impl true
  def read_scope, do: "scalable:read"

  @impl true
  def label, do: "Scalable Capital"

  @impl true
  def available?, do: Mcp.Scalable.OAuth.connected?()

  @impl true
  def net_worth(_opts), do: unavailable()

  @impl true
  def balances, do: unavailable()

  @impl true
  def holdings, do: unavailable()

  defp unavailable do
    if available?() do
      {:unavailable, @pending_contract_reason}
    else
      {:unavailable, "Scalable Capital is not connected"}
    end
  end
end
