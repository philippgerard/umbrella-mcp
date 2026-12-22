defmodule Mcp.Food.ArchiveProvider do
  @moduledoc """
  The scheduled food-photo S3 archive as a Data Sources adapter. The worker has no
  complete/current success ledger, so the card exposes truthful configuration and
  schedule only. Bounded failed/partial runs remain available in diagnostics.
  """
  @behaviour Mcp.Provider

  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "food"

  @impl true
  def id, do: "photo-archive"

  @impl true
  def source do
    days = Application.get_env(:mcp, :archive_after_days, 7)

    %{
      mcp: mcp(),
      id: id(),
      name: "Food photo archive",
      blurb: "Moves eligible local food photos to verified S3 cold storage.",
      source_type: :scheduled_sync,
      configured: storage().configured?(),
      enabled: true,
      schedule: "every 6 hours",
      direction: :outbound,
      status_tracked: false,
      last_run_at: nil,
      last_success_at: nil,
      last_error: nil,
      details: [%{label: "archive after", value: "#{days} days"}],
      manage_url: "/settings"
    }
  end

  defp storage, do: Application.get_env(:mcp, :food_storage, Mcp.Food.Storage)
end
