defmodule Mcp.Crm.Provider do
  @moduledoc """
  Data Sources adapter for the write-only, metadata-only Beeper bridge.

  The adapter reports durable receipts and coverage from CRM storage. A past
  upload is never presented as a live connection, and an unset ingest token
  keeps the source disabled by default.
  """

  @behaviour Mcp.Provider

  alias Mcp.Crm.ChatActivity
  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "crm"

  @impl true
  def id, do: "chat-activity"

  @impl true
  def source do
    status = ChatActivity.source_status()
    configured = configured?()

    %{
      mcp: mcp(),
      id: id(),
      name: "Chat activity",
      blurb:
        "Receives closed-schema direct-chat daily metadata; the local bridge must filter content before upload.",
      source_type: :push_intake,
      configured: configured,
      enabled: configured,
      schedule: "when the local bridge uploads",
      direction: :inbound,
      status_tracked: true,
      last_run_at: Provider.iso_to_s(status.last_success_at),
      last_success_at: Provider.iso_to_s(status.last_success_at),
      last_error: if(status.available, do: nil, else: "CRM chat metadata storage unavailable"),
      last_outcome: last_outcome(status),
      writer_lease: writer_lease_status(),
      details: details(status),
      manage_url: "/settings"
    }
  end

  defp last_outcome(%{available: false}), do: :failed
  defp last_outcome(%{last_success_at: value}) when is_binary(value), do: :ok
  defp last_outcome(_status), do: :unknown

  defp configured? do
    case Application.get_env(:mcp, :beeper_ingest_token) do
      token when is_binary(token) ->
        Mcp.Secrets.normalize_value("beeper", "ingest_token", token) == {:ok, token}

      _ ->
        false
    end
  end

  defp writer_lease_status do
    case ChatActivity.writer_lease_status() do
      {:ok, status} when is_map(status) -> status
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp details(status) do
    [
      %{label: "source instances", value: Integer.to_string(status.instances)},
      coverage_detail(status)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp coverage_detail(%{coverage_from_utc: from, coverage_to_utc: to} = status)
       when is_binary(from) and is_binary(to) do
    state = if status.coverage_complete, do: "complete", else: "partial"

    %{
      label: "latest upload coverage",
      value: "#{String.slice(from, 0, 10)} → #{String.slice(to, 0, 10)} · #{state}"
    }
  end

  defp coverage_detail(_status), do: nil
end
