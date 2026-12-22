defmodule Mcp.Food.AnalysisProvider do
  @moduledoc """
  Data Sources adapter for on-demand background food analysis.

  Covers both logged modalities — photo and text — because both are analysed by
  `Mcp.Food.LogFoodWorker`. `id/0` stays `"photo-analysis"`: it is the stable
  key for existing sync-failure rows and the Console's DOM anchor, and renaming
  it would orphan recorded history for a cosmetic gain.
  """

  @behaviour Mcp.Provider

  import Ecto.Query

  alias Mcp.Food.Entry
  alias Mcp.Provider
  alias Mcp.Repos.Food, as: Repo

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "food"

  @impl true
  def id, do: "photo-analysis"

  @impl true
  def source do
    latest = latest_analyzed_entry()
    last_success = latest_successful_entry()
    pending = pending_count()

    %{
      mcp: mcp(),
      id: id(),
      name: "Food analysis",
      blurb: "Identifies logged meals and stores their estimated nutrition in the background.",
      source_type: :scheduled_sync,
      configured: present?(Application.get_env(:mcp, :openrouter_api_key)),
      enabled: true,
      schedule: "on demand · after each logged meal",
      direction: :inbound,
      status_tracked: true,
      last_run_at: timestamp(latest),
      last_success_at: timestamp(last_success),
      last_error: latest_error(latest),
      last_outcome: outcome(latest),
      details: [%{label: "pending", value: Integer.to_string(pending)}],
      manage_url: "/inspector?view=records&context=food",
      manage_label: "inspect entries",
      status_label: "recent analysis"
    }
  end

  @analyzed_modalities ["image", "text"]

  defp latest_analyzed_entry do
    from(e in Entry,
      where: e.input_modality in @analyzed_modalities,
      order_by: [desc: e.logged_at, desc: e.id],
      limit: 1
    )
    |> Repo.one()
  end

  defp latest_successful_entry do
    from(e in Entry,
      where:
        e.input_modality in @analyzed_modalities and
          e.status in ["analyzed", "needs_review", "partial"],
      order_by: [desc: e.logged_at, desc: e.id],
      limit: 1
    )
    |> Repo.one()
  end

  defp pending_count do
    from(e in Entry,
      where: e.input_modality in @analyzed_modalities and e.status == "unanalyzed",
      select: count(e.id)
    )
    |> Repo.one()
  end

  defp timestamp(nil), do: nil
  defp timestamp(%Entry{logged_at: timestamp}), do: Provider.ms_to_s(timestamp)

  defp latest_error(%Entry{status: "failed", status_reason: reason}), do: reason
  defp latest_error(_entry), do: nil

  defp outcome(%Entry{status: "partial"}), do: :partial
  defp outcome(%Entry{status: "failed"}), do: :failed
  defp outcome(%Entry{status: status}) when status in ["analyzed", "needs_review"], do: :ok
  defp outcome(_entry), do: :unknown

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false
end
