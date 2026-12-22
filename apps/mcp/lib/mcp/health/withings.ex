defmodule Mcp.Health.Withings do
  @moduledoc """
  Withings adapter facade for the MCP tools: connection status + on-demand
  force-sync. (Unknown meastypes are auto-bucketed by the sync, so there is no
  separate unmapped diagnostic as there is for Whoop sports.)
  """
  alias Mcp.Health.{Providers, OAuth}
  alias Mcp.Health.Withings.Sync

  @doc "Connection + last-sync status (+ whether the server has client creds)."
  def status do
    Providers.status(:withings) |> Map.put(:configured, OAuth.configured?(:withings))
  end

  @doc "Run a sync now (synchronous). `{:ok, counts}` | `{:error, message}`."
  def force_sync(opts \\ []) do
    cond do
      not OAuth.configured?(:withings) ->
        {:error,
         "Withings is not configured on the server (set WITHINGS_CLIENT_ID / WITHINGS_CLIENT_SECRET)."}

      not Providers.connected?(:withings) ->
        {:error, "Withings is not connected — link it on the Console Data Sources page first."}

      true ->
        Sync.run(opts)
    end
  end
end
