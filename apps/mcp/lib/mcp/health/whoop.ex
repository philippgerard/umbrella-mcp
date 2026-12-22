defmodule Mcp.Health.Whoop do
  @moduledoc """
  Whoop adapter facade for the MCP tools: connection status, on-demand force-sync,
  and the unmapped-sports diagnostic (sport_names seen in stored workouts that the
  dictionary doesn't yet map — surface them and add to `Mcp.Health.Whoop.Mapping`).
  """
  alias Mcp.Health.{Providers, OAuth}
  alias Mcp.Health.Whoop.{Sync, Mapping}
  alias Mcp.Repos.Health, as: Repo

  @doc "Connection + last-sync status (+ whether the server has client creds)."
  def status do
    Providers.status(:whoop) |> Map.put(:configured, OAuth.configured?(:whoop))
  end

  @doc "Run a sync now (synchronous). `{:ok, counts}` | `{:error, message}`."
  def force_sync(opts \\ []) do
    cond do
      not OAuth.configured?(:whoop) ->
        {:error,
         "Whoop is not configured on the server (set WHOOP_CLIENT_ID / WHOOP_CLIENT_SECRET)."}

      not Providers.connected?(:whoop) ->
        {:error, "Whoop is not connected — link it on the Console Data Sources page first."}

      true ->
        Sync.run(opts)
    end
  end

  @doc "Distinct sport_names in stored Whoop workouts that are NOT in the mapping dictionary."
  def unmapped_sports do
    %{rows: rows} =
      Repo.query!(
        "SELECT raw_payload FROM activity_events WHERE source = 'whoop' AND raw_payload IS NOT NULL",
        []
      )

    rows
    |> Enum.flat_map(fn [rp] ->
      case Jason.decode(rp) do
        {:ok, %{"sport_name" => sn}} when is_binary(sn) -> [sn]
        _ -> []
      end
    end)
    |> Enum.reject(&Mapping.mapped?/1)
    |> Enum.frequencies()
    |> Enum.map(fn {name, count} ->
      %{"sport_name" => name, "count" => count, "currently_mapped_to" => "other"}
    end)
    |> Enum.sort_by(& &1["count"], :desc)
  end
end
