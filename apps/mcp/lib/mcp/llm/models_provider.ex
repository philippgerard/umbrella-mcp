defmodule Mcp.Llm.ModelsProvider do
  @moduledoc """
  The daily OpenRouter model-catalog refresh as a Data Sources adapter. Chat
  traffic itself is request-driven; this card covers only the periodic metadata
  import used by the Console model picker. The cache stores successful refreshes
  but no complete/current attempt ledger, so worker outcome is explicitly
  untracked here; bounded failed refreshes remain available in diagnostics.
  """
  @behaviour Mcp.Provider

  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "llm"

  @impl true
  def id, do: "openrouter-models"

  @impl true
  def source do
    %{
      mcp: mcp(),
      id: id(),
      name: "OpenRouter catalog",
      blurb: "Refreshes the account-visible model catalog used by the LLM Console.",
      source_type: :scheduled_sync,
      configured: present?(Application.get_env(:mcp, :openrouter_api_key)),
      enabled: true,
      schedule: "on boot · every 24h",
      direction: :inbound,
      status_tracked: false,
      last_run_at: nil,
      last_success_at: nil,
      last_error: nil,
      details: [%{label: "models", value: Integer.to_string(Mcp.Llm.Models.count())}],
      manage_url: "/llm",
      manage_label: "open LLM"
    }
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false
end
