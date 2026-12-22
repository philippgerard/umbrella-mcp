defmodule Mcp.Music.Provider do
  @moduledoc """
  Last.fm as a credential-backed scheduled data source.

  Unlike the OAuth adapters, this source has no account session or disconnect
  action. Its Console card reads the existing durable Music sync ledger and links
  to Settings for the username/API-key configuration.
  """

  @behaviour Mcp.Provider

  alias Mcp.Music.Sync
  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "music"

  @impl true
  def id, do: "lastfm"

  @impl true
  def source do
    status = Sync.status(include_library: false)
    incremental = normalize_lane(status.incremental)
    backfill = normalize_lane(status.backfill)

    %{
      mcp: "music",
      id: id(),
      name: "Last.fm",
      blurb: "Hourly recent sync + resumable full-history import.",
      source_type: :scheduled_sync,
      configured: status.configured,
      schedule: "hourly",
      direction: :inbound,
      status_tracked: true,
      enabled: status.enabled,
      account: status.username,
      last_run_at: lane_value(incremental, :last_run_at),
      last_success_at: lane_value(incremental, :last_success_at),
      last_error: latest_error(incremental, backfill),
      manage_url: "/settings",
      sync: %{incremental: incremental, backfill: backfill}
    }
  end

  defp normalize_lane(nil), do: nil

  defp normalize_lane(state) when is_map(state) do
    state
    |> Map.update(:last_run_at, nil, &Provider.ms_to_s/1)
    |> Map.update(:last_success_at, nil, &Provider.ms_to_s/1)
  end

  defp lane_value(nil, _key), do: nil
  defp lane_value(lane, key), do: Map.get(lane, key)

  defp latest_error(incremental, backfill) do
    [incremental, backfill]
    |> Enum.filter(fn
      %{status: "error", last_error: error} when is_binary(error) and error != "" -> true
      _ -> false
    end)
    |> Enum.sort_by(&(Map.get(&1, :last_run_at) || 0), :desc)
    |> List.first()
    |> case do
      nil -> nil
      lane -> lane.last_error
    end
  end
end
