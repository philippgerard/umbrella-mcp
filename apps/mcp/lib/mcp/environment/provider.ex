defmodule Mcp.Environment.Provider do
  @moduledoc """
  Open-Meteo weather, air-quality, and pollen over Environment's stored location
  timeline. The weather refresh never reads CalDAV. Its outcome comes from a
  dedicated durable ledger; reads never trigger a remote refresh.
  """
  @behaviour Mcp.Provider

  alias Mcp.Environment.Home
  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "environment"

  @impl true
  def id, do: "weather"

  @impl true
  def source do
    state = Mcp.Environment.get_sync_state("weather")
    enabled = Application.get_env(:mcp, :environment_sync_enabled, false)
    home = Home.account_label()
    days_back = Application.get_env(:mcp, :environment_reconcile_days_back, 7)

    %{
      mcp: mcp(),
      id: id(),
      name: "Weather",
      blurb: "Stored-location weather, air quality, and pollen from Open-Meteo.",
      source_type: :scheduled_sync,
      configured: not is_nil(home),
      enabled: enabled,
      schedule: "every 6 hours",
      direction: :inbound,
      status_tracked: true,
      account: home,
      last_run_at: state |> state_value(:last_run_at) |> Provider.ms_to_s(),
      last_success_at: state |> state_value(:last_success_at) |> Provider.ms_to_s(),
      last_error: state_value(state, :last_error),
      last_outcome: last_outcome(state),
      details: [
        %{label: "window", value: "#{days_back}d history · completed days · missing hours only"}
      ],
      manage_url: "/inspector?view=records&context=environment&collection=days",
      manage_label: "view records"
    }
  end

  defp state_value(nil, _field), do: nil
  defp state_value(state, field), do: Map.get(state, field)

  defp last_outcome(nil), do: :unknown

  defp last_outcome(state) do
    error = state_value(state, :last_error)
    row_count = state_value(state, :last_row_count)

    cond do
      error in [nil, ""] and is_integer(state_value(state, :last_run_at)) -> :ok
      is_binary(error) and error != "" and is_integer(row_count) and row_count > 0 -> :partial
      is_binary(error) and error != "" -> :failed
      true -> :unknown
    end
  end
end
