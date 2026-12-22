defmodule Mcp.Health.Provider do
  @moduledoc """
  Shared `Mcp.Provider` adapter logic for the health wearables (Whoop / Withings),
  which differ only by provider atom. `Mcp.Health.Provider.Whoop` / `.Withings`
  are the behaviour modules; both delegate here. Storage + OAuth live in
  `Mcp.Health.Providers` / `Mcp.Health.OAuth`.
  """
  alias Mcp.Provider

  @descriptions %{
    whoop: "Recovery, strain, workouts, sleep & cycles.",
    withings: "Body composition, blood pressure, temperature, SpO2 & sleep."
  }

  def group, do: Provider.group(:health)

  def source(provider) when provider in [:whoop, :withings] do
    st = Mcp.Health.Providers.status(provider)
    sync_enabled = Mcp.Health.OAuth.config(provider).enabled
    journal_import = provider == :whoop && Mcp.Health.Whoop.JournalImport.status()

    source = %{
      mcp: "health",
      id: to_string(provider),
      name: provider |> to_string() |> String.capitalize(),
      blurb: @descriptions[provider],
      source_type: :oauth,
      configured: Mcp.Health.OAuth.configured?(provider),
      schedule: schedule(provider),
      direction: :inbound,
      status_tracked: true,
      connected: st.connected,
      sync_enabled: sync_enabled,
      sync_pending: st.sync_pending and sync_enabled,
      token_expired: st.token_expired,
      token_expires_at: Provider.ms_to_s(st.token_expires_at),
      scope: st.scope,
      last_run_at: Provider.ms_to_s(st.last_run_at),
      last_success_at: Provider.ms_to_s(st.last_success_at),
      last_error: st.last_error,
      last_outcome: st.last_outcome,
      manage_url: Mcp.Health.OAuth.connect_url(provider),
      reauthorize_supported: true
    }

    if journal_import do
      Map.merge(source, %{
        capabilities: %{journal_import: true},
        journal_import: journal_import
      })
    else
      source
    end
  end

  defp schedule(:whoop), do: "every 15 min"
  defp schedule(:withings), do: "hourly"

  def disconnect(provider) when provider in [:whoop, :withings],
    do: Mcp.Health.Providers.clear_tokens(provider)
end

defmodule Mcp.Health.Provider.Whoop do
  @moduledoc "Whoop wearable as a health data-source adapter."
  @behaviour Mcp.Provider

  @impl true
  def group, do: Mcp.Health.Provider.group()
  @impl true
  def mcp, do: "health"
  @impl true
  def id, do: "whoop"
  @impl true
  def source, do: Mcp.Health.Provider.source(:whoop)
  @impl true
  def disconnect, do: Mcp.Health.Provider.disconnect(:whoop)
end

defmodule Mcp.Health.Provider.Withings do
  @moduledoc "Withings body-metrics as a health data-source adapter."
  @behaviour Mcp.Provider

  @impl true
  def group, do: Mcp.Health.Provider.group()
  @impl true
  def mcp, do: "health"
  @impl true
  def id, do: "withings"
  @impl true
  def source, do: Mcp.Health.Provider.source(:withings)
  @impl true
  def disconnect, do: Mcp.Health.Provider.disconnect(:withings)
end
